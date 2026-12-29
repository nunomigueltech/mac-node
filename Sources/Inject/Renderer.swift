import AppKit
import InjectBoot
import Metal
import ObjectiveC
import QuartzCore

/// The window's own layer tree, composed inside this process by Core Animation's renderer. Materials, filters and
/// layer shadows are drawn; the window server is not asked, so no permission is needed and nothing is shown.
@MainActor
enum Renderer {
    struct Pixels { var width: Int, height: Int, bytes: [UInt8] }  // BGRA, premultiplied, top row first

    /// The window at `scale`, with the window behind it under a popover, or nil with the reason in the log.
    static func picture(of window: NSWindow, scale: CGFloat, behind given: (image: CGImage, frame: CGRect)? = nil) -> CGImage? {
        let isPopover = "\(type(of: window))".contains("Popover")
        let behind = given ?? (isPopover ? backdrop(of: window, scale) : nil)
        var pixels: Pixels?
        if let exception = caught({ pixels = rendered(window, scale, behind: behind) }) { say("renderer threw \(exception)") }
        return pixels.flatMap(image)
    }

    static func serverWindow(of window: NSWindow) -> NSObject? {
        guard let ivar = class_getInstanceVariable(NSWindow.self, "_auxiliaryStorage"),
              let storage = object_getIvar(window, ivar) as? NSObject else { return nil }
        return Call.object(storage, "cgsWindow")
    }

    private static let device = MTLCreateSystemDefaultDevice()
    private static let queue = device?.makeCommandQueue()

    /// The parent window's picture, for a popover whose material shows what lies behind it.
    private static func backdrop(of window: NSWindow, _ scale: CGFloat) -> (image: CGImage, frame: CGRect)? {
        guard let parent = window.parent ?? NSApp.windows.first(where: { $0.isVisible && $0 !== window && $0.styleMask.contains(.titled) }),
              let pixels = rendered(parent, scale, behind: nil), let picture = image(pixels) else { return nil }
        return (picture, parent.frame.offsetBy(dx: -window.frame.minX, dy: -window.frame.minY))
    }

    private static func rendered(_ window: NSWindow, _ scale: CGFloat, behind: (image: CGImage, frame: CGRect)?) -> Pixels? {
        guard let device, let queue else { say("no Metal device"); return nil }
        guard var root = window.contentView?.superview?.layer else { say("the frame view has no layer"); return nil }
        while let up = root.superlayer { root = up }
        // The tree can be in one context at a time: lend it to the renderer, then give it back.
        let context = serverWindow(of: window).flatMap { Call.object($0, "contentContext") }
        let ownsRoot = (context?.value(forKey: "layer") as? CALayer) === root
        let width = Int((window.frame.width * scale).rounded()), height = Int((window.frame.height * scale).rounded())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { say("no texture"); return nil }
        // A new texture's content is undefined, and a popover does not cover its corners.
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: [UInt8](repeating: 0, count: width * height * 4), bytesPerRow: width * 4)
        let renderer = CARenderer(mtlTexture: texture, options: [kCARendererColorSpace: colours, kCARendererMetalCommandQueue: queue])

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if ownsRoot { context?.setValue(nil, forKey: "layer") }
        let host = CALayer()
        host.anchorPoint = .zero
        host.bounds = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        host.isGeometryFlipped = false
        let stage = CALayer()
        stage.anchorPoint = .zero
        stage.bounds = CGRect(origin: .zero, size: window.frame.size)
        stage.transform = CATransform3DMakeScale(scale, scale, 1)
        host.addSublayer(stage)
        let oldPosition = root.position
        if let behind {
            let back = CALayer()
            back.frame = behind.frame
            back.contents = behind.image
            stage.addSublayer(back)
        }
        stage.addSublayer(root)
        renderer.layer = host
        renderer.bounds = host.bounds
        CATransaction.commit()
        CATransaction.flush()

        renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
        renderer.addUpdate(renderer.bounds)
        renderer.render()
        renderer.endFrame()
        if let fence = queue.makeCommandBuffer() { fence.commit(); fence.waitUntilCompleted() }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        renderer.layer = nil
        root.removeFromSuperlayer()
        root.position = oldPosition
        if ownsRoot { context?.setValue(root, forKey: "layer") }
        CATransaction.commit()
        CATransaction.flush()

        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        // Flipping the layers instead turns some icons over: a layer's contents follow its tree's direction.
        let row = width * 4
        bytes = (0..<height).reversed().flatMap { bytes[($0 * row)..<(($0 + 1) * row)] }
        return Pixels(width: width, height: height, bytes: bytes)
    }

    private static let colours = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let pixelFormat = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    /// An empty bitmap to draw the windows' pictures into, in their own pixel format.
    static func bitmap(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: colours, bitmapInfo: pixelFormat)
    }

    private static func image(_ pixels: Pixels) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(pixels.bytes) as CFData) else { return nil }
        return CGImage(
                width: pixels.width, height: pixels.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: pixels.width * 4,
                space: colours, bitmapInfo: CGBitmapInfo(rawValue: pixelFormat),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Private AppKit objects, asked for by name.
@MainActor
enum Call {
    static func object(_ object: AnyObject, _ name: String) -> NSObject? {
        guard object.responds(to: NSSelectorFromString(name)) else { return nil }
        return object.perform(NSSelectorFromString(name))?.takeUnretainedValue() as? NSObject
    }

    static func value(_ key: String, _ object: NSObject) -> Any? {
        object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) : nil
    }

    static func isKind(_ object: NSObject, _ className: String) -> Bool {
        NSClassFromString(className).map { object.isKind(of: $0) } ?? false
    }
}

/// Runs AppKit code that may throw an Objective-C exception. Returns its text, or nil when all went well.
@MainActor
func caught(_ work: @escaping () -> Void) -> String? {
    harness_try(work).map { "\($0)" }
}
