import AppKit
import CoreGraphics
import CoreImage
import Foundation
import os

/// Cached native CoreGraphics/AppKit GPU overlay renderer for:
/// 1. **Scrolling Live Chat Layer** (`SourceType.liveChat`) — crisp broadcast chat feed composited in-layer.
/// 2. **Click-to-Highlight Comment Card** (Ecamm-style lower-third card) — composited above the live frame.
///
/// Re-rasterizes ONLY when chat revision, config, highlighted message ID, or pixel dimensions change.
public final class LiveChatOverlayRenderer: Sendable {
    private struct FeedCacheKey: Hashable, Sendable {
        let revision: UInt64
        let config: LiveChatLayerConfig
        let width: Int
        let height: Int
    }

    private struct HighlightCacheKey: Hashable, Sendable {
        let messageID: String
        let authorName: String
        let messageText: String
        let isSuperChat: Bool
        let superChatAmount: String?
        let canvasWidth: Int
        let canvasHeight: Int
    }

    private struct CacheState: @unchecked Sendable {
        var feedCache: [FeedCacheKey: CIImage] = [:]
        var highlightCache: (key: HighlightCacheKey, image: CIImage)?
    }

    private let cache = OSAllocatedUnfairLock(initialState: CacheState())

    public init() {}

    /// Renders a crisp, bottom-aligned scrolling live chat panel texture for a `.liveChat` `VideoLayer`.
    public func renderScrollingFeed(
        messages: [LiveChatMessage],
        revision: UInt64,
        config: LiveChatLayerConfig,
        pixelSize: CGSize
    ) -> CIImage? {
        let w = max(64, Int(pixelSize.width.rounded()))
        let h = max(64, Int(pixelSize.height.rounded()))
        let key = FeedCacheKey(revision: revision, config: config, width: w, height: h)

        if let cached = cache.withLockUnchecked({ $0.feedCache[key] }) {
            return cached
        }

        guard let rendered = rasterizeScrollingFeed(messages: messages, config: config, width: w, height: h) else {
            return nil
        }

        cache.withLockUnchecked { st in
            if st.feedCache.count > 12 {
                st.feedCache.removeAll(keepingCapacity: true)
            }
            st.feedCache[key] = rendered
        }
        return rendered
    }

    /// Renders an Ecamm-style broadcast lower-third comment card positioned in canvas coordinates.
    public func renderHighlightCard(
        message: LiveChatMessage,
        canvasSize: CGSize
    ) -> CIImage? {
        let cw = max(320, Int(canvasSize.width.rounded()))
        let ch = max(180, Int(canvasSize.height.rounded()))
        let key = HighlightCacheKey(
            messageID: message.id,
            authorName: message.authorName,
            messageText: message.messageText,
            isSuperChat: message.isSuperChat,
            superChatAmount: message.superChatAmountDisplay,
            canvasWidth: cw,
            canvasHeight: ch
        )

        if let cached = cache.withLockUnchecked({ st -> CIImage? in
            st.highlightCache?.key == key ? st.highlightCache?.image : nil
        }) {
            return cached
        }

        guard let rendered = rasterizeHighlightCard(message: message, canvasSize: CGSize(width: cw, height: ch)) else {
            return nil
        }

        cache.withLockUnchecked { st in
            st.highlightCache = (key, rendered)
        }
        return rendered
    }

    public func clearCache() {
        cache.withLockUnchecked { st in
            st.feedCache.removeAll()
            st.highlightCache = nil
        }
    }

    // MARK: - Scrolling Feed Rasterization

    private func rasterizeScrollingFeed(
        messages: [LiveChatMessage],
        config: LiveChatLayerConfig,
        width: Int,
        height: Int
    ) -> CIImage? {
        let size = CGSize(width: width, height: height)
        guard let ctx = makeFlippedBitmapContext(width: width, height: height) else { return nil }

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        defer { NSGraphicsContext.restoreGraphicsState() }

        let bounds = CGRect(origin: .zero, size: size)
        let radius = min(config.cornerRadius, min(size.width, size.height) * 0.25)

        // Backdrop panel
        if config.backgroundOpacity > 0.01 {
            let bgPath = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
            NSColor(white: 0.06, alpha: config.backgroundOpacity).setFill()
            bgPath.fill()

            NSColor(white: 1.0, alpha: min(0.18, config.backgroundOpacity * 0.25)).setStroke()
            bgPath.lineWidth = 1.5
            bgPath.stroke()
        }

        let pad: CGFloat = max(14, size.width * 0.035)
        let headerH: CGFloat = max(32, config.fontSize * 1.45)

        // Header bar ("LIVE CHAT")
        let headerTitle = NSAttributedString(
            string: "LIVE CHAT",
            attributes: [
                .font: NSFont.systemFont(ofSize: max(12, config.fontSize * 0.58), weight: .bold),
                .foregroundColor: NSColor(white: 0.88, alpha: 0.9)
            ]
        )
        let dotSize: CGFloat = max(8, config.fontSize * 0.36)
        let dotRect = CGRect(x: pad, y: (headerH - dotSize) * 0.5 + 2, width: dotSize, height: dotSize)
        NSColor.systemRed.setFill()
        NSBezierPath(ovalIn: dotRect).fill()
        headerTitle.draw(at: CGPoint(x: dotRect.maxX + 8, y: (headerH - headerTitle.size().height) * 0.5 + 2))

        // Header divider
        NSColor(white: 1.0, alpha: 0.12).setFill()
        NSBezierPath.fill(CGRect(x: pad, y: headerH, width: max(1, size.width - pad * 2), height: 1))

        let contentTop = headerH + 10
        let contentWidth = max(40, size.width - pad * 2)
        let visibleMessages = Array(messages.suffix(config.maxVisibleMessages))

        if visibleMessages.isEmpty {
            let emptyAttr = NSAttributedString(
                string: "Waiting for live chat messages…",
                attributes: [
                    .font: NSFont.systemFont(ofSize: max(13, config.fontSize * 0.82), weight: .medium),
                    .foregroundColor: NSColor(white: 0.72, alpha: 0.85)
                ]
            )
            let emptySize = emptyAttr.size()
            let emptyY = contentTop + max(8, (size.height - contentTop - pad - emptySize.height) * 0.5)
            emptyAttr.draw(at: CGPoint(x: pad, y: emptyY))
        } else {
            // Stack from bottom upward so newest messages are always cleanly visible at the bottom.
            var cursorY = size.height - pad
            let cardGap: CGFloat = max(8, config.fontSize * 0.35)
            let cardPadX: CGFloat = max(10, config.fontSize * 0.45)
            let cardPadY: CGFloat = max(7, config.fontSize * 0.32)
            let timeFormatter = DateFormatter()
            timeFormatter.dateFormat = "HH:mm"

            for msg in visibleMessages.reversed() {
                let attributed = buildFeedMessageAttributedString(
                    msg,
                    config: config,
                    timeFormatter: timeFormatter
                )
                let textMaxWidth = max(30, contentWidth - cardPadX * 2)
                let measured = attributed.boundingRect(
                    with: CGSize(width: textMaxWidth, height: size.height),
                    options: [.usesLineFragmentOrigin, .usesFontLeading]
                )
                let cardHeight = ceil(measured.height) + cardPadY * 2
                let cardY = cursorY - cardHeight
                if cardY < contentTop {
                    break
                }

                let cardRect = CGRect(x: pad, y: cardY, width: contentWidth, height: cardHeight)
                let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: 10, yRadius: 10)
                if msg.isSuperChat {
                    let accent = msg.superChatAccentHex.flatMap { TextLayerRenderer.parseHexColor($0) } ?? NSColor.systemYellow
                    accent.withAlphaComponent(0.32).setFill()
                    cardPath.fill()
                    accent.withAlphaComponent(0.95).setStroke()
                    cardPath.lineWidth = 2
                    cardPath.stroke()
                } else {
                    NSColor(white: 1.0, alpha: 0.08).setFill()
                    cardPath.fill()
                }

                attributed.draw(
                    with: CGRect(
                        x: cardRect.minX + cardPadX,
                        y: cardRect.minY + cardPadY,
                        width: textMaxWidth,
                        height: ceil(measured.height) + 4
                    ),
                    options: [.usesLineFragmentOrigin, .usesFontLeading]
                )
                cursorY = cardY - cardGap
            }
        }

        guard let cgImage = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cgImage)
    }

    private func buildFeedMessageAttributedString(
        _ msg: LiveChatMessage,
        config: LiveChatLayerConfig,
        timeFormatter: DateFormatter
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let baseFont = NSFont.systemFont(ofSize: config.fontSize, weight: .regular)
        let authorFont = NSFont.systemFont(ofSize: config.fontSize, weight: .bold)

        if config.showTimestamps {
            let ts = NSAttributedString(
                string: "\(timeFormatter.string(from: msg.publishedAt)) ",
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: max(11, config.fontSize * 0.72), weight: .regular),
                    .foregroundColor: NSColor(white: 0.68, alpha: 0.9)
                ]
            )
            out.append(ts)
        }

        if config.showBadges, let badge = msg.roleBadgeLabel {
            let badgeColor: NSColor = msg.isOwner ? .systemYellow : (msg.isModerator ? .systemCyan : .systemGreen)
            out.append(
                NSAttributedString(
                    string: "[\(badge)] ",
                    attributes: [
                        .font: NSFont.systemFont(ofSize: max(11, config.fontSize * 0.72), weight: .heavy),
                        .foregroundColor: badgeColor
                    ]
                )
            )
        }

        if msg.isSuperChat, let amt = msg.superChatAmountDisplay, !amt.isEmpty {
            out.append(
                NSAttributedString(
                    string: "\(amt) • ",
                    attributes: [
                        .font: NSFont.systemFont(ofSize: config.fontSize, weight: .heavy),
                        .foregroundColor: NSColor.systemYellow
                    ]
                )
            )
        }

        let authorColor: NSColor = msg.isOwner ? .systemYellow : (msg.isModerator ? .systemTeal : NSColor(red: 0.60, green: 0.85, blue: 1.0, alpha: 1.0))
        out.append(
            NSAttributedString(
                string: "\(msg.authorName): ",
                attributes: [
                    .font: authorFont,
                    .foregroundColor: authorColor
                ]
            )
        )

        out.append(
            NSAttributedString(
                string: msg.messageText,
                attributes: [
                    .font: baseFont,
                    .foregroundColor: NSColor.white
                ]
            )
        )
        return out
    }

    // MARK: - Click-to-Highlight Lower-Third Card Rasterization

    private func rasterizeHighlightCard(
        message: LiveChatMessage,
        canvasSize: CGSize
    ) -> CIImage? {
        let scale = canvasSize.height / 1080.0
        let maxCardWidth = min(canvasSize.width * 0.76, max(420, 1280 * scale))
        let padX = 28.0 * scale
        let padY = 20.0 * scale
        let avatarDiameter = 68.0 * scale
        let avatarGap = 20.0 * scale

        let authorFont = NSFont.systemFont(ofSize: max(16, 28 * scale), weight: .bold)
        let bodyFont = NSFont.systemFont(ofSize: max(18, 34 * scale), weight: .medium)
        let badgeFont = NSFont.systemFont(ofSize: max(12, 20 * scale), weight: .heavy)

        let textMaxW = max(180, maxCardWidth - padX * 2 - avatarDiameter - avatarGap)

        let authorAttr = NSMutableAttributedString(
            string: message.authorName,
            attributes: [
                .font: authorFont,
                .foregroundColor: message.isSuperChat ? NSColor.systemYellow : NSColor(red: 0.65, green: 0.88, blue: 1.0, alpha: 1.0)
            ]
        )
        if let badge = message.roleBadgeLabel {
            authorAttr.append(
                NSAttributedString(
                    string: "   \(badge)",
                    attributes: [
                        .font: badgeFont,
                        .foregroundColor: NSColor(white: 0.92, alpha: 0.9)
                    ]
                )
            )
        }
        if message.isSuperChat, let amt = message.superChatAmountDisplay, !amt.isEmpty {
            authorAttr.append(
                NSAttributedString(
                    string: "   •   \(amt) SUPER CHAT",
                    attributes: [
                        .font: badgeFont,
                        .foregroundColor: NSColor.systemYellow
                    ]
                )
            )
        }

        let bodyAttr = NSAttributedString(
            string: message.messageText,
            attributes: [
                .font: bodyFont,
                .foregroundColor: NSColor.white
            ]
        )

        let authorBounds = authorAttr.boundingRect(
            with: CGSize(width: textMaxW, height: 120 * scale),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let bodyBounds = bodyAttr.boundingRect(
            with: CGSize(width: textMaxW, height: canvasSize.height * 0.32),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )

        let contentTextWidth = min(textMaxW, max(ceil(authorBounds.width), ceil(bodyBounds.width)) + 8)
        let cardWidth = min(maxCardWidth, max(380 * scale, padX * 2 + avatarDiameter + avatarGap + contentTextWidth))
        let textStackHeight = ceil(authorBounds.height) + 8 * scale + ceil(bodyBounds.height)
        let cardHeight = max(avatarDiameter + padY * 2, textStackHeight + padY * 2)

        let shadowPad = ceil(20 * scale)
        let imgW = Int(ceil(cardWidth + shadowPad * 2))
        let imgH = Int(ceil(cardHeight + shadowPad * 2))
        guard let ctx = makeFlippedBitmapContext(width: imgW, height: imgH) else { return nil }

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        defer { NSGraphicsContext.restoreGraphicsState() }

        let cardRect = CGRect(x: shadowPad, y: shadowPad, width: cardWidth, height: cardHeight)
        let cornerRadius = 18.0 * scale
        let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: cornerRadius, yRadius: cornerRadius)

        // Subtle broadcast drop shadow
        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -6 * scale)
        shadow.shadowBlurRadius = 14 * scale
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
        shadow.set()

        let accentColor: NSColor = message.isSuperChat
            ? (message.superChatAccentHex.flatMap { TextLayerRenderer.parseHexColor($0) } ?? .systemYellow)
            : NSColor(red: 0.16, green: 0.56, blue: 0.98, alpha: 1.0)

        NSColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 0.94).setFill()
        cardPath.fill()

        // Clear shadow before drawing crisp inner elements
        NSShadow().set()

        // Left accent stripe + subtle border
        accentColor.withAlphaComponent(message.isSuperChat ? 0.95 : 0.75).setStroke()
        cardPath.lineWidth = max(2, 3 * scale)
        cardPath.stroke()

        // Avatar circle with author monogram
        let avatarRect = CGRect(
            x: cardRect.minX + padX,
            y: cardRect.minY + (cardHeight - avatarDiameter) * 0.5,
            width: avatarDiameter,
            height: avatarDiameter
        )
        accentColor.setFill()
        NSBezierPath(ovalIn: avatarRect).fill()

        let initial = String(message.authorName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased()
        let initialAttr = NSAttributedString(
            string: initial.isEmpty ? "?" : initial,
            attributes: [
                .font: NSFont.systemFont(ofSize: avatarDiameter * 0.48, weight: .heavy),
                .foregroundColor: NSColor.white
            ]
        )
        let initSize = initialAttr.size()
        initialAttr.draw(
            at: CGPoint(
                x: avatarRect.midX - initSize.width * 0.5,
                y: avatarRect.midY - initSize.height * 0.5
            )
        )

        // Author + Body text
        let textX = avatarRect.maxX + avatarGap
        let textTopY = cardRect.minY + (cardHeight - textStackHeight) * 0.5
        authorAttr.draw(
            with: CGRect(x: textX, y: textTopY, width: contentTextWidth, height: ceil(authorBounds.height) + 4),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        bodyAttr.draw(
            with: CGRect(
                x: textX,
                y: textTopY + ceil(authorBounds.height) + 8 * scale,
                width: contentTextWidth,
                height: ceil(bodyBounds.height) + 6
            ),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )

        guard let cgImage = ctx.makeImage() else { return nil }
        // Position bottom-center of canvas in Core Image Y-up coordinates (safe 5% bottom margin)
        let ciCard = CIImage(cgImage: cgImage)
        let tx = (canvasSize.width - CGFloat(imgW)) * 0.5
        let ty = max(12 * scale, canvasSize.height * 0.05) - shadowPad
        return ciCard.transformed(by: CGAffineTransform(translationX: tx, y: ty))
    }

    private func makeFlippedBitmapContext(width: Int, height: Int) -> CGContext? {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        return ctx
    }
}
