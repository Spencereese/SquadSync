import XCTest
import ImageIO
import UniformTypeIdentifiers
import UIKit
@testable import SquadSync

/// The photo encoder on the simulator (ImageIO and UIKit, so not on the Linux
/// harness): downscale to 2048 px on the long edge, respect the camera's
/// orientation, never upscale, and keep nothing from the source's metadata (no
/// location, no camera, no capture time).
final class ChatPhotoEncoderTests: XCTestCase {
    // UIKit and ImageIO: runs on the Mac simulator only (the Linux harness skips it).
    /// A JPEG with a GPS fix, camera EXIF, TIFF make/model, and an orientation.
    private func cameraJPEG(width: Int, height: Int, orientation: Int = 1) throws -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            return format
        }())
        let image = renderer.image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width / 4, height: height / 4))
        }
        let cgImage = try XCTUnwrap(image.cgImage)
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 35.4676,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 97.5164,
                kCGImagePropertyGPSLongitudeRef: "W"
            ],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2026:11:29 15:55:00",
                kCGImagePropertyExifLensModel: "Test Lens 26mm",
                kCGImagePropertyExifUserComment: "secret note"
            ],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "TestMaker",
                kCGImagePropertyTIFFModel: "TestPhone 99"
            ]
        ]
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let data = output as Data
        // The fixture really carries what the encoder must drop.
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let read = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertNotNil(read[kCGImagePropertyGPSDictionary], "fixture has no GPS")
        return data
    }

    private func properties(_ data: Data) throws -> [CFString: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source).map { $0 as String }, UTType.jpeg.identifier)
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    func testLocationCameraAndCaptureTimeAreGone() throws {
        let encoded = try XCTUnwrap(ChatPhotoEncoder.encode(try cameraJPEG(width: 1200, height: 900)))
        let read = try properties(encoded.jpeg)
        XCTAssertNil(read[kCGImagePropertyGPSDictionary], "location must not survive")
        let exif = read[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        XCTAssertNil(exif[kCGImagePropertyExifDateTimeOriginal])
        XCTAssertNil(exif[kCGImagePropertyExifLensModel])
        XCTAssertNil(exif[kCGImagePropertyExifUserComment])
        let tiff = read[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        XCTAssertNil(tiff[kCGImagePropertyTIFFMake])
        XCTAssertNil(tiff[kCGImagePropertyTIFFModel])
        let raw = String(decoding: encoded.jpeg, as: UTF8.self)
        XCTAssertFalse(raw.contains("TestPhone"))
        XCTAssertFalse(raw.contains("secret note"))
    }

    func testACameraSizedPhotoComesDownTo2048OnTheLongEdge() throws {
        let encoded = try XCTUnwrap(ChatPhotoEncoder.encode(try cameraJPEG(width: 4032, height: 3024)))
        XCTAssertEqual(encoded.width, 2048)
        XCTAssertEqual(encoded.height, 1536)
        let read = try properties(encoded.jpeg)
        XCTAssertEqual((read[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, 2048)
        XCTAssertEqual((read[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, 1536)
        XCTAssertLessThanOrEqual(encoded.jpeg.count, ChatPhotoPath.maxBytes)
    }

    func testATallScreenshotKeepsItsShape() throws {
        let encoded = try XCTUnwrap(ChatPhotoEncoder.encode(ChatPhotoSamples.jpeg(width: 1290, height: 2796, hue: 0.4)))
        XCTAssertEqual(encoded.height, 2048)
        XCTAssertEqual(encoded.width, 945, accuracy: 1)
    }

    func testASmallPhotoIsNeverBlownUp() throws {
        let encoded = try XCTUnwrap(ChatPhotoEncoder.encode(try cameraJPEG(width: 800, height: 600)))
        XCTAssertEqual(encoded.width, 800)
        XCTAssertEqual(encoded.height, 600)
    }

    func testARotatedCameraPhotoIsDrawnUprightAndTheTagIsGone() throws {
        // Orientation 6: stored 1600x1200 landscape, shown 1200x1600 portrait.
        let encoded = try XCTUnwrap(ChatPhotoEncoder.encode(try cameraJPEG(width: 1600, height: 1200, orientation: 6)))
        XCTAssertEqual(encoded.width, 1200)
        XCTAssertEqual(encoded.height, 1600)
        let read = try properties(encoded.jpeg)
        let orientation = (read[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        XCTAssertEqual(orientation, 1, "pixels are already upright, so no tag rotates them again")
        XCTAssertNotNil(UIImage(data: encoded.jpeg))
    }

    func testSomethingThatIsntAnImageIsRefused() {
        XCTAssertNil(ChatPhotoEncoder.encode(Data("not a photo".utf8)))
        XCTAssertNil(ChatPhotoEncoder.encode(Data()))
    }
}
