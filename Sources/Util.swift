import Foundation

func formatTime(_ s: Double) -> String {
    let t = Int(max(0, s))
    return String(format: "%d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60)
}

func log(_ s: String) {
    FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
}
