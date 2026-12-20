#import <XCTest/XCTest.h>

#import <MtProtoKit/MTTcpTransport.h>
#import <MtProtoKit/MTDatacenterAddress.h>
#import <MtProtoKit/MTMessageTransaction.h>
#import <MtProtoKit/MTOutgoingMessage.h>
#import <MtProtoKit/MTPreparedMessage.h>
#import <MtProtoKit/MTIncomingMessage.h>

#import "MTPongMessage.h"
#import "MTTestSupport.h"

#import <arpa/inet.h>
#import <sys/socket.h>

// ice9: what ends the ping a transport sends after it connects (#346, #356).
// The connection is a real one, to a port that listens and never says a word;
// the pongs are handed to the transport the way MTProto hands them.

static const int64_t FirstPingId = 1000;

@interface MTPingTestDelegate : NSObject <MTTransportDelegate>

@property (atomic) int pings;
@property (atomic) bool updating;
@property (atomic) int closed;
@property (atomic) int pingsWhenClosed;
// How long the pings after the first take to be written.
@property (atomic) NSTimeInterval laterPingsTake;
// Called with each ping's message id, on the transport's queue.
@property (nonatomic, copy) void (^onPing)(MTTransport *transport, int64_t messageId);

@end

@implementation MTPingTestDelegate

- (void)transportReadyForTransaction:(MTTransport *)transport scheme:(MTTransportScheme *)__unused scheme transportSpecificTransaction:(MTMessageTransaction *)transaction forceConfirmations:(bool)__unused forceConfirmations transactionReady:(void (^)(NSArray *))transactionReady {
    if (transaction != nil) {
        MTOutgoingMessage *ping = transaction.messagePayload.firstObject;
        int64_t messageId = FirstPingId + self.pings;
        self.pings += 1;
        MTPreparedMessage *prepared = [[MTPreparedMessage alloc] initWithData:ping.data messageId:messageId seqNo:0 salt:0 requiresConfirmation:false hasHighPriority:false];
        dispatch_block_t written = ^{
            transaction.completion(@{}, @{ping.internalId: prepared}, @{});
        };
        if (messageId != FirstPingId && self.laterPingsTake != 0.0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(self.laterPingsTake * NSEC_PER_SEC)), dispatch_get_main_queue(), written);
        } else {
            written();
        }
        if (self.onPing != nil) {
            self.onPing(transport, messageId);
        }
    }
    transactionReady(@[]);
}

- (void)transportConnectionContextUpdateStateChanged:(MTTransport *)__unused transport isUpdatingConnectionContext:(bool)isUpdatingConnectionContext {
    self.updating = isUpdatingConnectionContext;
}

- (void)transportConnectionStateChanged:(MTTransport *)__unused transport isConnected:(bool)isConnected proxySettings:(MTSocksProxySettings *)__unused proxySettings {
    if (!isConnected) {
        self.pingsWhenClosed = self.pings;
        self.closed += 1;
    }
}

@end

@interface MTActualizationPingTests : XCTestCase {
    int _listener;
    MTContext *_context;
    MTTcpTransport *_transport;
    MTPingTestDelegate *_delegate;
}
@end

@implementation MTActualizationPingTests

- (void)setUp {
    // The kernel completes connections to a listening socket by itself, so
    // nothing has to accept them.
    struct sockaddr_in address = { .sin_len = sizeof(address), .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    socklen_t length = sizeof(address);
    _listener = socket(AF_INET, SOCK_STREAM, 0);
    XCTAssertEqual(bind(_listener, (struct sockaddr *)&address, length), 0);
    XCTAssertEqual(listen(_listener, 16), 0);
    XCTAssertEqual(getsockname(_listener, (struct sockaddr *)&address, &length), 0);

    _context = MTTestMakeContext(false);
    MTDatacenterAddress *silent = [[MTDatacenterAddress alloc] initWithIp:@"127.0.0.1" port:ntohs(address.sin_port) preferForMedia:false restrictToTcp:false cdn:false preferForProxy:false secret:nil];
    MTTransportScheme *scheme = [[MTTransportScheme alloc] initWithTransportClass:[MTTcpTransport class] address:silent media:false];
    _delegate = [[MTPingTestDelegate alloc] init];
    _transport = [[MTTcpTransport alloc] initWithDelegate:_delegate context:_context datacenterId:2 schemes:@[scheme] proxySettings:nil usageCalculationInfo:nil getLogPrefix:nil];
}

- (void)tearDown {
    [_transport stop];
    close(_listener);
}

- (void)pong:(int64_t)messageId to:(MTTransport *)transport {
    MTPongMessage *pong = [[MTPongMessage alloc] initWithMessageId:messageId pingId:1];
    MTIncomingMessage *message = [[MTIncomingMessage alloc] initWithMessageId:1 seqNo:0 authKeyId:0 sessionId:0 salt:0 timestamp:0 size:0 body:pong];
    [(MTTcpTransport *)transport mtProto:(MTProto *)[NSNull null] receivedMessage:message authInfoSelector:MTDatacenterAuthInfoSelectorPersistent networkType:0];
}

// Every answer takes 4.5 s, longer than the 3 s after which the next ping goes.
- (void)testAPongToAnEarlierPingEndsTheWait {
    __weak MTActualizationPingTests *weakSelf = self;
    _delegate.onPing = ^(MTTransport *transport, int64_t messageId) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf pong:messageId to:transport];
        });
    };
    [_transport setDelegateNeedsTransaction];

    XCTAssertTrue(MTTestWaitUntil(5.0, ^bool { return _delegate.updating; }), @"the ping never went");
    XCTAssertTrue(MTTestWaitUntil(8.0, ^bool { return !_delegate.updating; }), @"a pong came and the app still says it is updating");
    XCTAssertEqual(_delegate.pings, 2, @"the pong to the first ping came after the second went");

    // Past the point where seven unanswered pings would have dropped it.
    XCTAssertFalse(MTTestWaitUntil(20.0, ^bool { return _delegate.closed != 0 || _delegate.updating; }), @"a connection that answers was dropped");
    XCTAssertEqual(_delegate.pings, 2, @"an answered connection is not pinged again");
}

// The second ping goes at 3 s and is written at 6 s; the pong to the first
// comes between the two.
- (void)testAPingWrittenAfterThePongDoesNotStartTheWaitAgain {
    _delegate.laterPingsTake = 3.0;
    __weak MTActualizationPingTests *weakSelf = self;
    _delegate.onPing = ^(MTTransport *transport, int64_t messageId) {
        if (messageId == FirstPingId) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [weakSelf pong:messageId to:transport];
            });
        }
    };
    [_transport setDelegateNeedsTransaction];

    XCTAssertTrue(MTTestWaitUntil(5.0, ^bool { return _delegate.updating; }), @"the ping never went");
    XCTAssertTrue(MTTestWaitUntil(8.0, ^bool { return !_delegate.updating; }), @"the pong was not counted");
    XCTAssertEqual(_delegate.pings, 2, @"the second ping was not on its way when the pong came");
    XCTAssertFalse(MTTestWaitUntil(6.0, ^bool { return _delegate.updating; }), @"an answered connection says it is updating again");
}

- (void)testAConnectionThatNeverAnswersIsDropped {
    [_transport setDelegateNeedsTransaction];
    XCTAssertTrue(MTTestWaitUntil(5.0, ^bool { return _delegate.updating; }), @"the ping never went");
    XCTAssertFalse(MTTestWaitUntil(17.0, ^bool { return _delegate.closed != 0; }), @"dropped before seven pings had their time");
    XCTAssertTrue(MTTestWaitUntil(8.0, ^bool { return _delegate.closed != 0; }), @"a silent connection is held for good (#346)");
    XCTAssertEqual(_delegate.pingsWhenClosed, 7);
}

- (void)testAPongToAnotherPingEndsNothing {
    __weak MTActualizationPingTests *weakSelf = self;
    _delegate.onPing = ^(MTTransport *transport, __unused int64_t messageId) {
        [weakSelf pong:FirstPingId - 1 to:transport];
    };
    [_transport setDelegateNeedsTransaction];
    XCTAssertTrue(MTTestWaitUntil(5.0, ^bool { return _delegate.updating; }), @"the ping never went");
    XCTAssertFalse(MTTestWaitUntil(4.0, ^bool { return !_delegate.updating; }), @"a pong to a ping of somebody else's was counted");
}

@end
