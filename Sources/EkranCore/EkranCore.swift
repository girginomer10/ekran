import Foundation

/// App-wide constants.
public enum EkranApp {
    public static let name = "Ekran"
    public static let bundleIdentifier = "app.ekran.Ekran"
    public static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }
    public static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }
    /// Where the source code lives (shown in Settings › About).
    public static let sourceURL = URL(string: "https://github.com/girginomer10/ekran")!
    public static let licenseURL = URL(string: "https://github.com/girginomer10/ekran/blob/main/LICENSE")!
    /// Vendor ID used for virtual screens created by Ekran (lets us recognise our own displays).
    public static let virtualVendorID: UInt32 = 0xE4A1
}
