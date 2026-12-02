import CoreGraphics

/// Window frames in AppKit coordinates (origin bottom-left).
public enum PanelPlacement {
    public static func frame(beside drawer: CGRect, size: CGSize, visible: CGRect, gap: CGFloat = 8) -> CGRect {
        let w = min(size.width, visible.width)
        // As tall as wanted, but not taller than the room under the drawer's top edge.
        let h = min(size.height, max(drawer.maxY - visible.minY, 200), visible.height)
        // Left of the drawer if it fits; otherwise flush with the left screen edge (the window then overlaps the drawer, which is fine).
        var x = drawer.minX - gap - w
        if x < visible.minX {
            // Not enough room on the left: try the right of the drawer, else the left edge.
            let right = drawer.maxX + gap
            x = right + w <= visible.maxX ? right : visible.minX
        }
        let y = min(max(drawer.maxY - h, visible.minY), visible.maxY - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// Keep the requested size when it fits the screen, shifting the corner only as far as needed.
    public static func frame(anchoredAt topRight: CGPoint, size: CGSize, visible: CGRect) -> CGRect {
        let width = min(size.width, visible.width)
        let height = min(size.height, visible.height)
        let x = max(visible.minX, min(topRight.x, visible.maxX) - width)
        let y = max(visible.minY, min(topRight.y, visible.maxY) - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// Match the drawer's content, including window chrome, while preserving its opening corner.
    public static func drawerFrame(current: CGRect, size: CGSize, anchoredAt topRight: CGPoint, visible: CGRect? = nil) -> CGRect? {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        // AppKit can round the fitted frame to pixels. Ignore subpixel differences on each edge.
        let target = visible.map { frame(anchoredAt: topRight, size: size, visible: $0) }
            ?? CGRect(x: topRight.x - size.width, y: topRight.y - size.height, width: size.width, height: size.height)
        guard abs(current.minX - target.minX) > 0.5 || abs(current.minY - target.minY) > 0.5 ||
              abs(current.maxX - target.maxX) > 0.5 || abs(current.maxY - target.maxY) > 0.5 else { return nil }
        return target
    }
}
