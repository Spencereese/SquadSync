import SwiftUI
import UIKit
import ImageIO
import Photos
import UniformTypeIdentifiers

// Photo and screenshot sharing in the chat: the re-encode before upload, the
// photos in a bubble, the tray over the composer, and the full-screen viewer.
// The rules (paths, sizes, copy) are in Model/ChatPhotos.swift.

/// Downscale and re-encode a picked image: the long edge at most 2048 px, the
/// camera's rotation applied, then a fresh JPEG with no metadata at all (no
/// EXIF, no GPS location, no camera details). ImageIO reads only what it needs,
/// so a 48 MP photo never decodes at full size.
enum ChatPhotoEncoder {
    static func encode(_ data: Data, longEdge: Int = ChatPhotoSizing.longEdge, quality: Double = ChatPhotoSizing.jpegQuality) -> ChatPhotoEncoded? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        var width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        var height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        // EXIF orientations 5-8 are rotated a quarter turn: the drawn image is height x width.
        if let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue, (5...8).contains(orientation) {
            swap(&width, &height)
        }
        guard width > 0, height > 0 else { return nil }
        let target = ChatPhotoSizing.fitted(width: width, height: height, longEdge: longEdge)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(target.width, target.height),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        // Only the compression setting: nothing from the source's metadata is copied.
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return ChatPhotoEncoded(jpeg: output as Data, width: image.width, height: image.height)
    }

    /// A smaller decoded image for a thumbnail, off the main thread.
    static func thumbnail(_ data: Data, maxPixels: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

/// Generated photos for the mock backend and tests: a gradient, a few shapes and
/// the size written on it, so each one looks different on screen.
enum ChatPhotoSamples {
    static func jpeg(width: Int, height: Int, hue: Double) -> Data {
        let size = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            let base = hue.truncatingRemainder(dividingBy: 1)
            let colors = [
                UIColor(hue: base, saturation: 0.65, brightness: 0.85, alpha: 1).cgColor,
                UIColor(hue: (base + 0.15).truncatingRemainder(dividingBy: 1), saturation: 0.7, brightness: 0.45, alpha: 1).cgColor
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            }
            UIColor.white.withAlphaComponent(0.35).setFill()
            let side = min(size.width, size.height) / 3
            context.cgContext.fillEllipse(in: CGRect(x: size.width / 2 - side / 2, y: size.height / 2 - side / 2, width: side, height: side))
            let label = "\(width) x \(height)" as NSString
            label.draw(at: CGPoint(x: side / 4, y: side / 4), withAttributes: [
                .font: UIFont.boldSystemFont(ofSize: max(24, side / 5)),
                .foregroundColor: UIColor.white
            ])
        }
        return image.jpegData(compressionQuality: 0.85) ?? Data()
    }
}

/// Decoded thumbnails by path and size, so scrolling back doesn't decode again.
enum ChatPhotoImageCache {
    static let shared: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 120
        return cache
    }()

    static func key(_ path: String, _ pixels: Int) -> NSString {
        "\(path)@\(pixels)" as NSString
    }
}

/// One photo in a bubble: the image once loaded, a spinner while loading, and
/// "didn't load" with tap to try again. Reports its state for the bubble.
struct ChatPhotoThumb: View {
    let path: String
    let pixels: Int
    let load: (String) async throws -> Data
    let report: (ChatPhotoLoad) -> Void
    let onOpen: () -> Void

    @State private var image: UIImage?
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        ZStack {
            SQColor.surface2
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else if failed {
                VStack(spacing: SQSpace.xs) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(SQColor.danger)
                    Text("Tap to retry")
                        .font(SQType.micro)
                        .foregroundStyle(SQColor.muted)
                        .multilineTextAlignment(.center)
                }
                .padding(SQSpace.xs)
            } else {
                ProgressView()
            }
        }
        .clipped()
        .contentShape(Rectangle())
        .onTapGesture {
            if failed {
                failed = false
                attempt += 1
            } else if image != nil {
                onOpen()
            }
        }
        .task(id: "\(path)#\(attempt)") {
            await fetch()
        }
    }

    private func fetch() async {
        let key = ChatPhotoImageCache.key(path, pixels)
        if let cached = ChatPhotoImageCache.shared.object(forKey: key) {
            image = cached
            report(.loaded)
            return
        }
        report(.loading)
        do {
            let data = try await load(path)
            let size = pixels
            let decoded = await Task.detached(priority: .userInitiated) { ChatPhotoEncoder.thumbnail(data, maxPixels: size) }.value
            guard !Task.isCancelled else { return }
            guard let decoded else {
                failed = true
                report(.failed)
                return
            }
            ChatPhotoImageCache.shared.setObject(decoded, forKey: key)
            image = decoded
            report(.loaded)
        } catch {
            guard !Task.isCancelled else { return }
            failed = true
            report(.failed)
        }
    }
}

/// The photos of one message: one at its own shape (cropped only when very
/// tall or very wide), two side by side, three or four in a grid. While yours
/// uploads, a ring shows how far it got; a failed upload shows a warning.
struct ChatPhotoGrid: View {
    let attachments: [ChatAttachment]
    let upload: ChatPhotoUpload?
    let failed: Bool
    let load: (String) async throws -> Data
    let report: (String, ChatPhotoLoad) -> Void
    let onOpen: (Int) -> Void

    static let width: CGFloat = 240
    static let maxHeight: CGFloat = 320
    static let gap: CGFloat = 2

    var body: some View {
        content
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                if let upload, upload.phase != .failed, !failed {
                    ChatUploadRing(fraction: upload.fraction)
                } else if failed {
                    ZStack {
                        Color.black.opacity(0.35)
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.title)
                            .foregroundStyle(.white)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .allowsHitTesting(false)
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        if attachments.count == 1, let only = attachments.first {
            let size = ChatPhotoSizing.single(only, maxWidth: Double(Self.width), maxHeight: Double(Self.maxHeight))
            thumb(0, pixels: Int(size.width * 3)).frame(width: size.width, height: size.height)
        } else {
            let cell = (Self.width - Self.gap) / 2
            VStack(spacing: Self.gap) {
                HStack(spacing: Self.gap) {
                    thumb(0, pixels: Int(cell * 3)).frame(width: cell, height: cell)
                    if attachments.count > 1 {
                        thumb(1, pixels: Int(cell * 3)).frame(width: cell, height: cell)
                    }
                }
                if attachments.count == 3 {
                    thumb(2, pixels: Int(Self.width * 3)).frame(width: Self.width, height: cell)
                } else if attachments.count >= 4 {
                    HStack(spacing: Self.gap) {
                        thumb(2, pixels: Int(cell * 3)).frame(width: cell, height: cell)
                        thumb(3, pixels: Int(cell * 3)).frame(width: cell, height: cell)
                    }
                }
            }
        }
    }

    private func thumb(_ index: Int, pixels: Int) -> some View {
        let path = attachments[index].path
        return ChatPhotoThumb(
            path: path,
            pixels: pixels,
            load: load,
            report: { report(path, $0) },
            onOpen: { onOpen(index) }
        )
    }
}

/// Upload progress over a sending photo.
struct ChatUploadRing: View {
    let fraction: Double

    var body: some View {
        ZStack {
            Color.black.opacity(0.3)
            Circle()
                .stroke(Color.white.opacity(0.35), lineWidth: 4)
                .frame(width: 44, height: 44)
            Circle()
                .trim(from: 0, to: max(0.04, fraction))
                .stroke(Color.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: 44, height: 44)
                .animation(.easeOut(duration: 0.2), value: fraction)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Picked photos over the composer, each with a remove button, before Send.
struct ChatPhotoTray: View {
    let photos: [ChatPhotoEncoded]
    let preparing: Bool
    let onRemove: (UUID) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: SQSpace.s) {
                ForEach(Array(photos.enumerated()), id: \.element.id) { index, photo in
                    ZStack(alignment: .topTrailing) {
                        Group {
                            if let image = UIImage(data: photo.jpeg) {
                                Image(uiImage: image).resizable().scaledToFill()
                            } else {
                                SQColor.surface2
                            }
                        }
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .accessibilityElement()
                        .accessibilityLabel("Photo \(index + 1) of \(photos.count)")
                        .accessibilityIdentifier("photo-draft-\(index)")
                        Button { onRemove(photo.id) } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.body.weight(.semibold))
                                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .black.opacity(0.6))
                                .frame(minWidth: 44, minHeight: 44, alignment: .topTrailing)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .offset(x: 8, y: -8)
                        .accessibilityLabel("Remove photo \(index + 1)")
                        .accessibilityIdentifier("photo-draft-remove-\(index)")
                    }
                    .padding(.top, 8)
                    .padding(.trailing, 8)
                }
                if preparing {
                    ProgressView()
                        .frame(width: 64, height: 64)
                        .accessibilityLabel("Preparing photos")
                        .accessibilityIdentifier("photo-preparing")
                }
            }
            .padding(.horizontal, SQSpace.xs)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("photo-tray")
    }
}

/// Full screen: swipe between a message's photos, pinch or double-tap to zoom,
/// drag to pan when zoomed, swipe down (or Close) to go back. Save adds the
/// photo to your library (add-only permission); Share opens the share sheet.
struct ChatPhotoViewer: View {
    let target: ChatPhotoViewerTarget
    let load: (String) async throws -> Data
    let onClose: () -> Void
    let onToast: (String) -> Void

    @State private var index: Int
    @State private var images: [String: UIImage] = [:]
    @State private var failed: Set<String> = []
    @State private var dismissDrag: CGFloat = 0
    @State private var zoomed = false
    @State private var saving = false

    init(target: ChatPhotoViewerTarget, load: @escaping (String) async throws -> Data, onClose: @escaping () -> Void, onToast: @escaping (String) -> Void) {
        self.target = target
        self.load = load
        self.onClose = onClose
        self.onToast = onToast
        _index = State(initialValue: target.index)
    }

    private var currentPath: String { target.paths[min(index, target.paths.count - 1)] }

    var body: some View {
        ZStack {
            Color.black
                .opacity(1 - min(0.7, Double(abs(dismissDrag)) / 400))
                .ignoresSafeArea()
            pages
                .offset(y: dismissDrag)
            VStack {
                topBar
                Spacer()
            }
        }
        .contentShape(Rectangle())
        // Swipe down (or up) to close. On the whole viewer, not on the photo the
        // drag moves, and measured in global space: measured on the moving view, the
        // offset fed back into the translation, so a drag only ever read about half
        // its length and a short swipe never closed. Off while zoomed (the photo pans
        // instead); `.subviews` keeps pinch, pan, double tap and paging working.
        .simultaneousGesture(dismissGesture, including: zoomed ? .subviews : .all)
        .statusBarHidden()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("photo-viewer")
        .accessibilityAction(.escape) { onClose() }
    }

    @ViewBuilder
    private var pages: some View {
        if target.paths.count == 1 {
            page(0)
        } else {
            TabView(selection: $index) {
                ForEach(target.paths.indices, id: \.self) { position in
                    page(position).tag(position)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .automatic))
        }
    }

    private func page(_ position: Int) -> some View {
        let path = target.paths[position]
        return Group {
            if let image = images[path] {
                ChatZoomableImage(
                    image: image,
                    label: target.paths.count > 1 ? "Photo \(position + 1) of \(target.paths.count)" : "Photo",
                    zoomed: $zoomed
                )
            } else if failed.contains(path) {
                VStack(spacing: SQSpace.s) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle)
                    Text(ChatPhotoCopy.loadFailed).font(SQType.body).multilineTextAlignment(.center)
                }
                .foregroundStyle(.white)
                .padding()
                .contentShape(Rectangle())
                .onTapGesture { failed.remove(path) }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("photo-viewer-failed")
            } else {
                ProgressView().tint(.white)
                    .accessibilityIdentifier("photo-viewer-loading")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .task(id: "\(path)#\(failed.contains(path))") {
            guard images[path] == nil, !failed.contains(path) else { return }
            do {
                let data = try await load(path)
                let decoded = await Task.detached(priority: .userInitiated) { UIImage(data: data)?.preparingForDisplay() }.value
                if let decoded { images[path] = decoded } else { failed.insert(path) }
            } catch {
                if !Task.isCancelled { failed.insert(path) }
            }
        }
    }

    private var dismissGesture: some Gesture {
        DragGesture(minimumDistance: 24, coordinateSpace: .global)
            .onChanged { value in
                guard !zoomed, ChatPhotoDismiss.isVertical(dx: value.translation.width, dy: value.translation.height) else { return }
                dismissDrag = value.translation.height
            }
            .onEnded { value in
                let close = ChatPhotoDismiss.shouldDismiss(
                    zoomed: zoomed,
                    dx: value.translation.width,
                    dy: value.translation.height,
                    predictedDy: value.predictedEndTranslation.height,
                    velocityDy: value.velocity.height
                )
                if close {
                    onClose()
                } else {
                    withAnimation(.spring(duration: 0.25)) { dismissDrag = 0 }
                }
            }
    }

    private var topBar: some View {
        HStack(spacing: SQSpace.s) {
            Button { onClose() } label: {
                Image(systemName: "xmark")
                    .font(.title3.weight(.semibold))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Close")
            .accessibilityIdentifier("photo-viewer-close")
            if target.paths.count > 1 {
                Text("\(index + 1) of \(target.paths.count)")
                    .font(SQType.label)
                    .accessibilityIdentifier("photo-viewer-position")
            }
            Spacer(minLength: SQSpace.s)
            if let image = images[currentPath] {
                ShareLink(item: Image(uiImage: image), preview: SharePreview("Photo", image: Image(uiImage: image))) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.title3.weight(.semibold))
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Share")
                .accessibilityIdentifier("photo-viewer-share")
                Button { save(image) } label: {
                    Image(systemName: "square.and.arrow.down")
                        .font(.title3.weight(.semibold))
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .disabled(saving)
                .accessibilityLabel("Save to Photos")
                .accessibilityIdentifier("photo-viewer-save")
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, SQSpace.m)
        .opacity(dismissDrag == 0 ? 1 : 0)
    }

    private func save(_ image: UIImage) {
        saving = true
        Task {
            let done = await ChatPhotoSaver.save(image)
            saving = false
            onToast(done)
        }
    }
}

/// Adds a photo to the library with add-only access.
enum ChatPhotoSaver {
    static func save(_ image: UIImage) async -> String {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return ChatPhotoCopy.saveDenied }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }
            return ChatPhotoCopy.saved
        } catch {
            return ChatPhotoCopy.saveFailed
        }
    }
}

/// One photo that pinches from 1x to 4x, double-taps between 1x and 2.5x, and
/// pans while zoomed. Its accessibility value says the zoom.
struct ChatZoomableImage: View {
    let image: UIImage
    let label: String
    @Binding var zoomed: Bool

    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    static let maxScale: CGFloat = 4

    var body: some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFit()
            .scaleEffect(scale)
            .offset(offset)
            .gesture(
                MagnifyGesture()
                    .onChanged { value in
                        scale = min(Self.maxScale, max(1, lastScale * value.magnification))
                        zoomed = scale > 1.01
                    }
                    .onEnded { _ in
                        lastScale = scale
                        if scale <= 1.01 { reset() }
                    }
            )
            .simultaneousGesture(
                DragGesture()
                    .onChanged { value in
                        guard scale > 1.01 else { return }
                        offset = CGSize(width: lastOffset.width + value.translation.width, height: lastOffset.height + value.translation.height)
                    }
                    .onEnded { _ in lastOffset = offset }
            )
            .onTapGesture(count: 2) {
                withAnimation(.spring(duration: 0.3)) {
                    if scale > 1.01 { reset() } else { setScale(2.5) }
                }
            }
            .accessibilityElement()
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel(label)
            .accessibilityValue("Zoom \(Int((scale * 100).rounded()))%")
            .accessibilityIdentifier("photo-viewer-image")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: setScale(min(Self.maxScale, scale + 0.5))
                case .decrement: scale - 0.5 <= 1 ? reset() : setScale(scale - 0.5)
                @unknown default: break
                }
            }
    }

    private func setScale(_ value: CGFloat) {
        scale = value
        lastScale = value
        zoomed = value > 1.01
    }

    private func reset() {
        scale = 1
        lastScale = 1
        offset = .zero
        lastOffset = .zero
        zoomed = false
    }
}
