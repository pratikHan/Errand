import UIKit

/// Generated pictures for trying the app without a photo library.
enum SamplePhoto {
    static func make(number: Int) -> Data? {
        let hue = CGFloat(number % 12) / 12
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 3000, height: 2000))
        let image = renderer.image { context in
            UIColor(hue: hue, saturation: 0.6, brightness: 0.9, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 3000, height: 2000))
            let text = "\(number + 1)" as NSString
            let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: 900), .foregroundColor: UIColor.white]
            let size = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: (3000 - size.width) / 2, y: (2000 - size.height) / 2), withAttributes: attributes)
        }
        return image.jpegData(compressionQuality: 0.9)
    }
}
