#if DEBUG
import AppKit
import PDFKit

enum NativeSyntheticDocument {
    static func data() throws -> Data {
        let bytes = NSMutableData()
        var rect = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let output = CGDataConsumer(data: bytes),
              let context = CGContext(consumer: output, mediaBox: &rect, nil) else { throw ChatAPIError.invalidResponse }
        for number in 1...2 {
            context.beginPDFPage(nil)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            NSColor.white.setFill();rect.fill()
            let attributes:[NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize:28,weight:.semibold),.foregroundColor:NSColor.black]
            ("Native document preview" as NSString).draw(at:NSPoint(x:48,y:680),withAttributes:attributes)
            ("Page \(number) of 2" as NSString).draw(at:NSPoint(x:48,y:625),withAttributes:[.font:NSFont.systemFont(ofSize:18),.foregroundColor:NSColor.darkGray])
            ("Synthetic test content. No private data." as NSString).draw(at:NSPoint(x:48,y:580),withAttributes:[.font:NSFont.systemFont(ofSize:18),.foregroundColor:NSColor.darkGray])
            NSColor(calibratedRed:0.28,green:0.22,blue:0.34,alpha:1).setFill();NSRect(x:48,y:390,width:516,height:100).fill()
            NSColor(calibratedRed:0.44,green:0.82,blue:0.72,alpha:1).setFill();NSRect(x:48,y:270,width:516,height:100).fill()
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()
        return bytes as Data
    }
}
#endif
