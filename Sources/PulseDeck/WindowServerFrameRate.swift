import Darwin
import Foundation

enum WindowServerFrameRate {
    private typealias DefaultConnection = @convention(c) () -> UInt32
    private typealias PerformanceData = @convention(c) (
        UInt32, UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>,
        UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>
    ) -> Void

    private static let api: (connection: DefaultConnection, read: PerformanceData)? = {
        let path = "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"
        guard let library = dlopen(path, RTLD_LAZY | RTLD_LOCAL) else { return nil }
        guard let connection = dlsym(library, "_CGSDefaultConnection"),
              let read = dlsym(library, "CGSGetPerformanceData") else {
            dlclose(library)
            return nil
        }
        // The function pointers borrow the loaded framework for the life of the app.
        return (unsafeBitCast(connection, to: DefaultConnection.self),
                unsafeBitCast(read, to: PerformanceData.self))
    }()

    @MainActor
    static func current() -> Double? {
        guard let api else { return nil }
        let connection = api.connection()
        guard connection != 0 else { return nil }
        var framesPerSecond: Float = .nan
        var second: Float = .nan
        var third: Float = .nan
        var fourth: Float = .nan
        api.read(connection, &framesPerSecond, &second, &third, &fourth)
        guard framesPerSecond.isFinite, framesPerSecond >= 0 else { return nil }
        return Double(framesPerSecond)
    }

    static func text(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        return value.formatted(.number.precision(.fractionLength(0)))
    }
}
