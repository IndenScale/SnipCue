/// Optional observer. The engine never chooses a log location or persists pixels.
protocol ScrollObserver: AnyObject {
    var recordPixels: Bool { get }
    func record(_ event: String, _ fields: [String: Any])
    func captureFrame(_ rgba: [UInt8], label: String, width: Int, height: Int)
}
