public enum Studio {
    public static let name = "Terrain Studio"
    public static let identifier = "io.github.theisegoria.terrainstudio"
    public static let cli = "terrain-studio"
    /// The only typed version. A test compares it with project.yml, and release.sh with the built app.
    public static let version = "0.1.0"
    /// Help > Check for Updates opens this page in the browser. The app makes no request itself.
    public static let releases = "https://github.com/theisegoria/terrain-studio/releases"
    public static let projectExtension = "terrainproject"
    public static let sample = "River valley"
    public static let accent: UInt32 = 0x6A8F3A
    public static let symbol = "mountain.2"
    public static let yaw = 0.55
    public static let pitch = 0.52
}
