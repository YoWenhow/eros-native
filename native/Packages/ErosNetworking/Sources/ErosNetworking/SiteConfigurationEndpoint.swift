import Foundation
import ErosCore

public enum SiteConfigurationEndpoint {
    public static let path = "/uconfig.php"
    public static let contentType = "application/x-www-form-urlencoded"
    public static let maximumFormBytes = 256 * 1024

    public static func url(for site: Site) -> URL {
        URL(string: "https://\(ParsingPolicy().host(for: site))" + path)!
    }

    public static func isProfileID(_ value: String) -> Bool {
        guard let id = UInt64(value) else { return false }
        return String(id) == value
    }
}
