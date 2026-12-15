import Foundation
import CoreGraphics
import EkranCore

/// A failed step of a CGBeginDisplayConfiguration / CGCompleteDisplayConfiguration transaction.
struct DisplayConfigurationError: Error {
    let operation: String
    let code: CGError
}

extension DisplayService {
    /// Runs `body` inside a display configuration transaction and completes it with `option`.
    /// The transaction is cancelled when `body` throws.
    func performConfiguration(_ option: CGConfigureOption, _ body: (CGDisplayConfigRef) throws -> Void) throws {
        var reference: CGDisplayConfigRef?
        let begin = CGBeginDisplayConfiguration(&reference)
        guard begin == .success, let config = reference else {
            throw DisplayConfigurationError(operation: "begin the display configuration", code: begin)
        }
        do {
            try body(config)
        } catch {
            CGCancelDisplayConfiguration(config)
            throw error
        }
        let result = CGCompleteDisplayConfiguration(config, option)
        guard result == .success else {
            throw DisplayConfigurationError(operation: "apply the display configuration", code: result)
        }
    }
}

/// Throws a `DisplayConfigurationError` unless `result` is success.
func check(_ result: CGError, _ operation: String) throws {
    guard result == .success else { throw DisplayConfigurationError(operation: operation, code: result) }
}

/// Converts any error into a user-facing EkranError that includes the CoreGraphics error code.
func describeFailure(_ error: Error, _ message: String) -> EkranError {
    switch error {
    case let failure as DisplayConfigurationError:
        return EkranError("\(message) (\(Format.cgError(failure.code))).")
    case let ekran as EkranError:
        return ekran
    default:
        return EkranError("\(message): \(error.localizedDescription)")
    }
}
