/// Errand: durable, constraint-aware background work for Apple platforms.
///
/// Apps enqueue work with constraints, retries and chains. Errand runs that work
/// whenever the system allows and never loses it, but it does not promise exact timing.
public enum ErrandInfo {
    /// The library's semantic version.
    public static let version = "0.0.1"
}
