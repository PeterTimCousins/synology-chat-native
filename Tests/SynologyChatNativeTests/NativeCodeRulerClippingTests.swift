import AppKit
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeCodeRulerClippingTests:XCTestCase {
    func testDividerStaysInsideTheEditor() throws {
        _ = NSApplication.shared
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let scroll = NativeCodeEditor.CodeScrollView(frame: NSRect(x: 0, y: 75, width: 400, height: 150))
        let text = NativeCodeEditor.CodeTextView(frame: scroll.bounds)
        text.string = "First\nSecond\n"
        scroll.documentView = text
        let ruler = CodeLineRuler(scroll: scroll, textView: text)
        ruler.setText(text.string)
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        host.addSubview(scroll)
        let window = NSWindow(contentRect: host.frame, styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        scroll.tile()
        host.layoutSubtreeIfNeeded()

        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
        let edge = host.convert(ruler.bounds, from: ruler).maxX
        let x = Int((edge - 0.5) * scale)
        for y in [bitmap.pixelsHigh / 8, bitmap.pixelsHigh * 7 / 8] {
            let divider = try XCTUnwrap(bitmap.colorAt(x: x, y: y))
            let background = try XCTUnwrap(bitmap.colorAt(x: x + 4, y: y))
            XCTAssertEqual(divider, background, "The divider drew outside the editor at row \(y)")
        }
    }

    func testNumbersRemainWithPartiallyVisibleLinesWhileScrolling() throws {
        _ = NSApplication.shared
        let scroll = NativeCodeEditor.CodeScrollView(frame:NSRect(x:0,y:0,width:540,height:180))
        let text = NativeCodeEditor.CodeTextView(frame:NSRect(x:0,y:0,width:540,height:1000))
        text.isRichText = false;text.font = .monospacedSystemFont(ofSize:13,weight:.regular)
        text.textColor = .labelColor;text.backgroundColor = .textBackgroundColor;text.drawsBackground = true
        text.textContainerInset = NSSize(width:16,height:14)
        text.string = Array(repeating:"MMMMMMMMMMMM",count:60).joined(separator:"\n")
        scroll.documentView = text
        let ruler = CodeLineRuler(scroll:scroll,textView:text);ruler.setText(text.string)
        scroll.verticalRulerView = ruler;scroll.hasVerticalRuler = true;scroll.rulersVisible = true
        let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:540,height:180),styleMask:[],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false;window.contentView = scroll;window.appearance = NSAppearance(named:.darkAqua);scroll.appearance = window.appearance
        defer { window.contentView = nil;window.close() }
        scroll.tile();NativeCodeEditor.sizeDocument(scroll)
        let layout = try XCTUnwrap(text.layoutManager),container = try XCTUnwrap(text.textContainer)
        layout.ensureLayout(for:container)
        let laterGlyph = layout.glyphIndexForCharacter(at:13*20)
        let laterTop = layout.lineFragmentRect(forGlyphAt:laterGlyph,effectiveRange:nil).minY
        for (position,glyphIndex):(CGFloat,Int) in [(0,0),(16,0),(laterTop+16,laterGlyph)] {
            scroll.contentView.scroll(to:NSPoint(x:scroll.contentView.bounds.minX,y:position));scroll.reflectScrolledClipView(scroll.contentView)
            XCTAssertEqual(scroll.contentView.bounds.minY,position,accuracy:0.1)
            var glyph = layout.boundingRect(forGlyphRange:NSRange(location:glyphIndex,length:1),in:container)
            glyph.origin.x += text.textContainerOrigin.x;glyph.origin.y += text.textContainerOrigin.y
            let glyphBox = scroll.convert(glyph,from:text),rulerBox = scroll.convert(ruler.bounds,from:ruler)
            let bitmap = try XCTUnwrap(scroll.bitmapImageRepForCachingDisplay(in:scroll.bounds))
            scroll.effectiveAppearance.performAsCurrentDrawingAppearance { scroll.cacheDisplay(in:scroll.bounds,to:bitmap) }
            if let folder = ProcessInfo.processInfo.environment["NATIVE_CODE_RULER_CLIPPING_EVIDENCE"] {
                let directory = URL(fileURLWithPath:folder);try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
                try XCTUnwrap(bitmap.representation(using:.png,properties:[:])).write(to:directory.appendingPathComponent("scroll-\(Int(position)).png"))
            }
            let sx = CGFloat(bitmap.pixelsWide)/scroll.bounds.width,sy = CGFloat(bitmap.pixelsHigh)/scroll.bounds.height
            func inkRows(_ region:NSRect)throws->[CGFloat] {
                let rect = scroll.isFlipped ? region : NSRect(x:region.minX,y:scroll.bounds.height-region.maxY,width:region.width,height:region.height)
                var rows:[CGFloat] = []
                for y in max(0,Int(floor(rect.minY*sy)))..<min(bitmap.pixelsHigh,Int(ceil(rect.maxY*sy))) {
                    for x in max(0,Int(floor(rect.minX*sx)))..<min(bitmap.pixelsWide,Int(ceil(rect.maxX*sx))) {
                        let color = try XCTUnwrap(bitmap.colorAt(x:x,y:y)?.usingColorSpace(.sRGB))
                        if min(color.redComponent,color.greenComponent,color.blueComponent)>0.4 { rows.append((CGFloat(y)+0.5)/sy);break }
                    }
                }
                return rows
            }
            let textRows = try inkRows(glyphBox)
            XCTAssertFalse(textRows.isEmpty,"The actual source glyph must still be visible at scroll \(position)")
            let numberRows = try inkRows(NSRect(x:rulerBox.maxX-22,y:glyphBox.minY,width:14,height:glyphBox.height))
            XCTAssertFalse(numberRows.isEmpty,"Its number must remain alongside the still-visible source line at scroll \(position)")
            if let nt = numberRows.min(),let nb = numberRows.max(),let tt = textRows.min(),let tb = textRows.max() {
                XCTAssertEqual((nt+nb)/2,(tt+tb)/2,accuracy:3)
            }
        }
        XCTAssertFalse(window.isVisible)
    }
    func testTrailingEmptyLineNumberRendersForLFAndCRLFWithoutChangingText() throws {
        _ = NSApplication.shared
        for (name,ending) in [("lf","\n"),("crlf","\r\n")] {
            let content = "MMMMMMMMMMMM"+ending
            let scroll = NativeCodeEditor.CodeScrollView(frame:NSRect(x:0,y:0,width:540,height:180))
            let text = NativeCodeEditor.CodeTextView(frame:NSRect(x:0,y:0,width:540,height:180))
            text.isRichText = false;text.font = .monospacedSystemFont(ofSize:13,weight:.regular)
            text.textColor = .labelColor;text.backgroundColor = .textBackgroundColor;text.drawsBackground = true
            text.textContainerInset = NSSize(width:16,height:14);text.string = content;scroll.documentView = text
            let ruler = CodeLineRuler(scroll:scroll,textView:text);ruler.setText(content)
            scroll.verticalRulerView = ruler;scroll.hasVerticalRuler = true;scroll.rulersVisible = true
            let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:540,height:180),styleMask:[],backing:.buffered,defer:false)
            window.isReleasedWhenClosed = false;window.contentView = scroll;window.appearance = NSAppearance(named:.darkAqua);scroll.appearance = window.appearance
            defer { window.contentView = nil;window.close() }
            scroll.tile();NativeCodeEditor.sizeDocument(scroll)
            let layout = try XCTUnwrap(text.layoutManager),container = try XCTUnwrap(text.textContainer)
            layout.ensureLayout(for:container)
            XCTAssertTrue(layout.extraLineFragmentTextContainer === container)
            var empty = layout.extraLineFragmentRect
            XCTAssertGreaterThan(empty.height,0)
            empty.origin.y += text.textContainerOrigin.y
            let line = scroll.convert(empty,from:text),gutter = scroll.convert(ruler.bounds,from:ruler)
            let bitmap = try XCTUnwrap(scroll.bitmapImageRepForCachingDisplay(in:scroll.bounds))
            scroll.effectiveAppearance.performAsCurrentDrawingAppearance { scroll.cacheDisplay(in:scroll.bounds,to:bitmap) }
            if let folder = ProcessInfo.processInfo.environment["NATIVE_CODE_RULER_CLIPPING_EVIDENCE"] {
                let directory = URL(fileURLWithPath:folder);try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
                try XCTUnwrap(bitmap.representation(using:.png,properties:[:])).write(to:directory.appendingPathComponent("trailing-"+name+".png"))
            }
            let region = NSRect(x:gutter.maxX-22,y:line.minY,width:14,height:line.height)
            let rect = scroll.isFlipped ? region : NSRect(x:region.minX,y:scroll.bounds.height-region.maxY,width:region.width,height:region.height)
            let sx = CGFloat(bitmap.pixelsWide)/scroll.bounds.width,sy = CGFloat(bitmap.pixelsHigh)/scroll.bounds.height
            var pixels = 0
            for y in max(0,Int(floor(rect.minY*sy)))..<min(bitmap.pixelsHigh,Int(ceil(rect.maxY*sy))) {
                for x in max(0,Int(floor(rect.minX*sx)))..<min(bitmap.pixelsWide,Int(ceil(rect.maxX*sx))) {
                    let color = try XCTUnwrap(bitmap.colorAt(x:x,y:y)?.usingColorSpace(.sRGB))
                    if min(color.redComponent,color.greenComponent,color.blueComponent)>0.4 { pixels += 1 }
                }
            }
            XCTAssertGreaterThan(pixels,5,"The actual trailing empty line must have its number for \(name)")
            XCTAssertTrue(text.string.utf8.elementsEqual(content.utf8));XCTAssertFalse(window.isVisible)
        }
    }

}
