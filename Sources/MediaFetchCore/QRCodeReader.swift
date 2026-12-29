import CoreGraphics
import Foundation
import ImageIO
import Vision

/// Reads QR codes from an image, for share pages that only show a QR code
/// (a screenshot, a pasted picture or a dropped file). Runs on the Mac with
/// Apple's Vision framework; nothing is uploaded.
public enum QRCodeReader {
    public static func payloads(in image: CGImage) -> [String] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do { try handler.perform([request]) } catch { return [] }
        var seen = Set<String>()
        return (request.results ?? []).compactMap(\.payloadStringValue).filter { seen.insert($0).inserted }
    }

    public static func payloads(in data: Data) -> [String] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return [] }
        return payloads(in: image)
    }

    public static func payloads(inFile url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return payloads(in: data)
    }
}
