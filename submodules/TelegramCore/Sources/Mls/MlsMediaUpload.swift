import Foundation
import Postbox
import SwiftSignalKit
internal import TelegramApi
import ImageCompression
import UIKit
import AVFoundation

/// Sending a file into an encrypted conversation.
///
/// The file is encrypted on the way up and stored by the server as a document
/// full of random bytes - no mime type it recognises, no name, no dimensions,
/// no preview it could generate. Everything needed to make sense of it again
/// travels inside the message, in `mls.media`, encrypted to the two people in
/// the conversation.
///
/// The encryption itself is not new: `multipartUpload(encrypt:)` has been doing
/// this for secret chats for years. What is new is that the result is sent as
/// an ordinary document rather than through the secret-chat methods, so nothing
/// on the server has to change.

/// What kind of thing this is, since the mime type is not going with it.
enum MlsMediaKind: Int32 {
    case file = 0
    case image = 1
    case video = 2
    case voice = 3
    case roundVideo = 4
    case animation = 5
}

/// What has to be uploaded, read off the media that is being sent.
private struct MlsUploadable {
    let resource: MediaResource
    let kind: MlsMediaKind
    let mime: String
    let name: String
    let size: Int64
    let width: Int32
    let height: Int32
    let duration: Int32
}

private func uploadable(from media: Media) -> MlsUploadable? {
    if let image = media as? TelegramMediaImage {
        guard let largest = largestImageRepresentation(image.representations) else {
            return nil
        }
        return MlsUploadable(
            resource: largest.resource, kind: .image, mime: "image/jpeg", name: "photo.jpg",
            size: largest.resource.size ?? 0,
            width: largest.dimensions.width, height: largest.dimensions.height, duration: 0)
    }

    guard let file = media as? TelegramMediaFile else {
        return nil
    }

    var kind: MlsMediaKind = .file
    var width: Int32 = 0
    var height: Int32 = 0
    var duration: Int32 = 0
    var name = "file"
    for attribute in file.attributes {
        switch attribute {
        case let .FileName(fileName):
            name = fileName
        case let .ImageSize(size):
            width = size.width
            height = size.height
            if kind == .file {
                kind = .image
            }
        case .Animated:
            kind = .animation
        case let .Video(videoDuration, size, flags, _, _, _):
            kind = flags.contains(.instantRoundVideo) ? .roundVideo : .video
            width = size.width
            height = size.height
            duration = Int32(videoDuration)
        case let .Audio(isVoice, audioDuration, _, _, _):
            if isVoice {
                kind = .voice
            }
            duration = Int32(audioDuration)
        default:
            break
        }
    }

    return MlsUploadable(
        resource: file.resource, kind: kind, mime: file.mimeType, name: name,
        size: file.size ?? file.resource.size ?? 0,
        width: width, height: height, duration: duration)
}

/// Where the bytes come from when they are not on the phone (#268).
///
/// Through the message they came in, when there is one, so a file reference
/// the server has let expire can be refreshed the way upstream refreshes it -
/// a document from history, a forward, a file from the recent list.
///
/// Never for a file of a chat that encrypts. Refreshing a reference fetches
/// the message again and stores the server's copy over the one on the phone,
/// and the server's copy is ciphertext this device opened once and cannot open
/// again: the message would turn into a lock. Such a file is fetched by its
/// id and carries its own key, so it has nothing to refresh. Nor for a file
/// made on the phone, which no server holds.
func mlsSourceReference(media: Media, resource: MediaResource, explicitPartialReference: PartialMediaReference?) -> MediaResourceReference {
    if resource is MlsEncryptedFileResource || !(resource is TelegramCloudMediaResourceWithFileReference) {
        return .standalone(resource: resource)
    }
    let partial = (media as? TelegramMediaFile)?.partialReference
        ?? (media as? TelegramMediaImage)?.partialReference
        ?? explicitPartialReference
    guard let partial else {
        return .standalone(resource: resource)
    }
    // A message of a chat that encrypts, whatever the file: the server's copy
    // of it may be ciphertext, and refreshing would store that over the words.
    if case let .message(message) = partial, let sourcePeerId = message.id?.peerId, MlsRuntime.isEncrypted(peerId: sourcePeerId) {
        return .standalone(resource: resource)
    }
    return partial.mediaReference(media).resourceReference(resource)
}

/// The first frame of a video on disk, small: what its placeholder is made of.
///
/// The file has no extension, and AVFoundation will not read one without it,
/// so it is linked under one first - the way the cached first frame is made
/// in FetchCachedRepresentations.
func mlsFirstFrame(path: String) -> UIImage? {
    let linked = NSTemporaryDirectory() + "mls-frame-\(Int64.random(in: 0 ... Int64.max)).mp4"
    guard (try? FileManager.default.linkItem(atPath: path, toPath: linked)) != nil else {
        return nil
    }
    defer { let _ = try? FileManager.default.removeItem(atPath: linked) }
    let asset = AVURLAsset(url: URL(fileURLWithPath: linked))
    let generator = AVAssetImageGenerator(asset: asset)
    generator.maximumSize = CGSize(width: 160.0, height: 160.0)
    generator.appliesPreferredTrackTransform = true
    guard let frame = try? generator.copyCGImage(at: CMTime(seconds: 0.0, preferredTimescale: 600), actualTime: nil) else {
        Logger.shared.log("Mls", "no first frame could be read from the video, so it travels without a preview")
        return nil
    }
    return UIImage(cgImage: frame)
}

/// How long the bytes may show no sign of life, while the phone is online,
/// before the message is failed rather than left sending for ever (#268).
///
/// A sign of life is any change in the resource's status: a converter's
/// progress, a part downloaded. A long video being converted keeps moving; a
/// file nobody can fetch - a copy of our own whose bytes were cleared, a
/// reference that could not be refreshed - never does, and nothing else would
/// ever end the wait: the fetch of such a file either never answers or
/// swallows its own failure.
let mlsSourceStallLimit: Double = 60.0

/// When the bytes last showed a sign of life, and whether the phone is online.
private struct MlsSourceWatch {
    var lastSign = CFAbsoluteTimeGetCurrent()
    var online = false
}

/// Uploads the file encrypted and hands back a request that sends it as an
/// ordinary document, plus what the other side will need to open it.
///
/// Nothing if this media is not a file at all - a contact, a location, a poll -
/// and then the caller sends it as it always did. Those carry no bytes of their
/// own; what they do leak is a separate question and a separate issue.
func mlsUploadedMediaContent(network: Network, postbox: Postbox, peerId: PeerId, media: Media, text: String, explicitPartialReference: PartialMediaReference? = nil) -> Signal<PendingMessageUploadedContentResult, PendingMessageUploadError>? {
    guard let uploadable = uploadable(from: media) else {
        return nil
    }
    let source = mlsSourceReference(media: media, resource: uploadable.resource, explicitPartialReference: explicitPartialReference)

    // The size of the file as it is on disk, read before anything is sent.
    //
    // It is not the size on the media: an image's representation often does not
    // know it, and what the other side needs is exactly how many bytes come out
    // of the decryption. Get it wrong and the download never finishes - the
    // client waits for bytes that are not coming, which is what happened the
    // first time this was tried.
    // Waited for rather than sampled. A picture just chosen from the library is
    // still being written when the send begins, so the first answer is "not
    // here yet" - and reading a size from that failed the message outright.
    //
    // And the wait alone starts nothing: a video from the library, or a round
    // video just recorded, is not on disk until its converter has run, and
    // nothing else here would run it - the send sat at this line for ever,
    // waiting for a file nobody was writing. So the fetch is started beside
    // the wait, the way the ordinary outgoing-media path starts it, and both
    // are stopped together.
    //
    // And neither may wait for ever with nothing to show for it (#268): a
    // fetch that fails fails the message, and so do bytes that show no sign of
    // life for `mlsSourceStallLimit` while the phone is online. Either way the
    // message is marked as not sent, where the person can see it and try again.
    let resourceName = uploadable.resource.id.stringRepresentation
    let whole = Signal<MediaResourceData, PendingMessageUploadError> { subscriber in
        let watch = Atomic(value: MlsSourceWatch())
        let fetch = fetchedMediaResource(mediaBox: postbox.mediaBox, userLocation: .other, userContentType: .video, reference: source).start(error: { _ in
            Logger.shared.log("Mls", "the bytes of \(resourceName) could not be fetched, so the message is not sent")
            subscriber.putError(.generic)
        })
        let data = postbox.mediaBox.resourceData(uploadable.resource, option: .complete(waitUntilFetchStatus: false)).start(next: { next in
            subscriber.putNext(next)
            if next.complete {
                subscriber.putCompletion()
            }
        })
        let life = combineLatest(postbox.mediaBox.resourceStatus(uploadable.resource), network.connectionStatus).start(next: { _, connection in
            var online = false
            if case .online = connection {
                online = true
            }
            let _ = watch.modify { _ in MlsSourceWatch(lastSign: CFAbsoluteTimeGetCurrent(), online: online) }
        })
        let timer = SwiftSignalKit.Timer(timeout: 5.0, repeat: true, completion: {
            let now = CFAbsoluteTimeGetCurrent()
            let stalled = watch.modify { current in
                current.online ? current : MlsSourceWatch(lastSign: now, online: false)
            }
            if now - stalled.lastSign > mlsSourceStallLimit {
                Logger.shared.log("Mls", "the bytes of \(resourceName) showed no sign of coming for \(Int(mlsSourceStallLimit)) s, so the message is not sent")
                subscriber.putError(.generic)
            }
        }, queue: Queue())
        timer.start()
        return ActionDisposable {
            fetch.dispose()
            data.dispose()
            life.dispose()
            timer.invalidate()
        }
    }
    return whole
    |> filter { $0.complete }
    |> take(1)
    |> mapToSignal { data -> Signal<PendingMessageUploadedContentResult, PendingMessageUploadError> in
        var decryptedSize = uploadable.size
        if let attributes = try? FileManager.default.attributesOfItem(atPath: data.path), let size = attributes[.size] as? NSNumber {
            decryptedSize = size.int64Value
        }
        guard decryptedSize > 0 else {
            return .fail(.generic)
        }

        // The blurred placeholder, made here because the server cannot make one
        // - it is holding noise. A couple of hundred bytes, which is why it fits
        // inside the message rather than travelling as a file of its own.
        //
        // For a video, its first frame: without it a video over the size
        // fetched unasked is an empty bubble until it is opened.
        var thumbnail = Data()
        if uploadable.kind == .image, let image = UIImage(contentsOfFile: data.path),
           let mini = compressImageMiniThumbnail(image) {
            thumbnail = mini
        } else if uploadable.kind == .video || uploadable.kind == .roundVideo || uploadable.kind == .animation,
                  let frame = mlsFirstFrame(path: data.path), let mini = compressImageMiniThumbnail(frame) {
            thumbnail = mini
        }

    return multipartUpload(
        network: network,
        postbox: postbox,
        source: .resource(source),
        encrypt: true,
        tag: TelegramMediaResourceFetchTag(statsCategory: .file, userContentType: nil),
        hintFileSize: uploadable.size == 0 ? nil : uploadable.size,
        hintFileIsLarge: false,
        forceNoBigParts: false
    )
    |> mapError { _ -> PendingMessageUploadError in
        return .generic
    }
    |> mapToSignal { result -> Signal<PendingMessageUploadedContentResult, PendingMessageUploadError> in
        switch result {
        case let .progress(progress):
            return .single(.progress(PendingMessageUploadedContentProgress(progress: progress)))
        case .inputFile:
            // Asked for an encrypted upload and got a plain one. Nothing sane
            // to do with it: sending it would put the file up in the clear.
            return .fail(.generic)
        case let .inputSecretFile(file, containerSize, key):
            // The same parts that were just uploaded, named as an ordinary
            // file. `inputEncryptedFileUploaded` differs only in what it is
            // handed to, and what it is handed to lives in secret chats. Past
            // 10 MB the parts are big ones, and so is the plain twin (#265).
            let inputFile: Api.InputFile
            switch file {
            case let .inputEncryptedFileUploaded(uploaded):
                inputFile = .inputFile(.init(id: uploaded.id, parts: uploaded.parts, name: "file", md5Checksum: ""))
            case let .inputEncryptedFileBigUploaded(uploaded):
                inputFile = .inputFileBig(.init(id: uploaded.id, parts: uploaded.parts, name: "file"))
            default:
                return .fail(.generic)
            }

            // No mime type, no name, no dimensions, no thumbnail: every one of
            // those describes what the server is not allowed to see.
            let inputMedia = Api.InputMedia.inputMediaUploadedDocument(.init(
                flags: 0, file: inputFile, thumb: nil,
                mimeType: "application/octet-stream",
                attributes: [.documentAttributeFilename(.init(fileName: "file"))],
                stickers: nil, videoCover: nil, videoTimestamp: nil, ttlSeconds: nil))

            let descriptor = Api.mls.Content.Media(
                kind: uploadable.kind.rawValue,
                mime: uploadable.mime,
                name: uploadable.name,
                size: decryptedSize,
                width: uploadable.width,
                height: uploadable.height,
                duration: uploadable.duration,
                key: key.aesKey,
                iv: key.aesIv,
                thumb: thumbnail)

            Logger.shared.log("Mls", "uploaded \(containerSize) encrypted bytes of \(resourceName) for \(peerId); the message says \(decryptedSize)")

            return .single(.content(PendingMessageUploadedContentAndReuploadInfo(
                content: .media(inputMedia, text),
                reuploadInfo: nil,
                cacheReferenceKey: nil,
                mlsMedia: descriptor)))
        }
    }
    }
}

/// The files this device sent into an encrypted conversation, moved onto
/// resources that are simply there.
///
/// The sender keeps its own copy of what it sent, since the copy coming back is
/// ciphertext. For a video chosen from the library that copy is a reference to
/// the library asset, made again by its converter whenever anything asks for
/// it - and the converter begins by emptying the resource, whose complete file
/// is the very file being rewritten. A player that opened the video meanwhile
/// had nothing to play: it played once after the app started and then showed
/// only its preview (#225). The bytes are copied once, here, to a local file
/// that nothing remakes.
func mlsSteadySentMedia(_ media: [Media], mediaBox: MediaBox) -> [Media] {
    return media.map { item in
        guard let file = item as? TelegramMediaFile, mlsIsRemadeOnDemand(file.resource) else {
            return item
        }
        guard let source = mediaBox.completedResourcePath(file.resource), mlsFileSize(source) > 0 else {
            Logger.shared.log("Mls", "a sent file stays on \(file.resource.id.stringRepresentation): its bytes are not here to copy")
            return item
        }
        let steady = LocalFileMediaResource(fileId: Int64.random(in: Int64.min ... Int64.max), size: mlsFileSize(source))
        mediaBox.copyResourceData(steady.id, fromTempPath: source)
        Logger.shared.log("Mls", "a sent file moved off \(file.resource.id.stringRepresentation) onto \(steady.id.stringRepresentation)")
        return file.withUpdatedResource(steady)
    }
}

/// Made by a converter outside this module whenever asked - a library video,
/// a recorded one - rather than held as it is.
func mlsIsRemadeOnDemand(_ resource: MediaResource) -> Bool {
    return !(resource is LocalFileMediaResource || resource is MlsEncryptedFileResource
        || resource is SecretFileMediaResource || resource is TelegramCloudMediaResource)
}

private func mlsFileSize(_ path: String) -> Int64 {
    return ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0
}

