#if !GREED_PINNED_HELPER
/// A build that did not come from `scripts/build-mac.sh` (Xcode, `make open`) has no pinned helper hashes, so it cannot
/// install the helper. The scripted build compiles `build/generated/HelperPinData.swift` in its place.
enum HelperPinData {
    static let pins: HelperPins? = nil
}
#endif
