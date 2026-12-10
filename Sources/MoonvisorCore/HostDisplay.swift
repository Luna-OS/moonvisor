import CoreGraphics

/// Angaben zum Bildschirm des Macs.
public enum HostDisplay {
    /// Bildwiederholrate des Hauptbildschirms in Hz. Manche eingebauten Bildschirme nennen keine (0); dann 60 Hz,
    /// das passt auch zu ProMotion (120 Hz) im Takt. Die App nimmt lieber `NSScreen.maximumFramesPerSecond`.
    public static var refreshRate: Int {
        guard let mode = CGDisplayCopyDisplayMode(CGMainDisplayID()) else { return 60 }
        let rate = Int(mode.refreshRate.rounded())
        return (24...240).contains(rate) ? rate : 60
    }
}
