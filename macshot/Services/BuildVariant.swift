enum BuildVariant {
    #if OFFLINE
    static let isOffline = true
    static let displayName = "ShotCraft Offline"
    #else
    static let isOffline = false
    static let displayName = "ShotCraft"
    #endif
}
