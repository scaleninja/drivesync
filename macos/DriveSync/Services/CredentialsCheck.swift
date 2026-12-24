import Foundation

/// Validates a `client_secret.json` downloaded from the Google Cloud Console the same way
/// `dsync init --credentials` does: it must be a Desktop-app client (top-level key `installed`).
enum CredentialsCheck: Hashable {
    case valid(clientID: String, projectID: String?)
    case webClient
    case invalid(String)

    static func check(_ url: URL) -> CredentialsCheck {
        guard let data = try? Data(contentsOf: url) else {
            return .invalid(String(localized: "The file could not be read.", comment: "The chosen OAuth client file is unreadable"))
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .invalid(String(localized: "This is not a JSON file.", comment: "The chosen OAuth client file is not JSON"))
        }
        if object["installed"] == nil, object["web"] != nil {
            return .webClient
        }
        guard let installed = object["installed"] as? [String: Any],
              let clientID = installed["client_id"] as? String,
              installed["client_secret"] is String else {
            return .invalid(String(localized: "This file has no \"installed\" section with a client ID and secret. Download the JSON for a Desktop app OAuth client.",
                                   comment: "The chosen OAuth client file is missing the expected fields"))
        }
        return .valid(clientID: clientID, projectID: installed["project_id"] as? String)
    }

    /// The client id and secret, read the same way `dsync init --credentials` reads them.
    /// Passing these to dsync in its environment keeps the secret out of the command line and
    /// means the child process never has to open the file itself.
    static func clientPair(from url: URL) -> (id: String, secret: String)? {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let installed = object["installed"] as? [String: Any],
              let id = installed["client_id"] as? String,
              let secret = installed["client_secret"] as? String else { return nil }
        return (id, secret)
    }

    var isValid: Bool {
        if case .valid = self { return true }
        return false
    }

    var message: String {
        switch self {
        case .valid(let clientID, let project):
            if let project {
                return String(localized: "Desktop app client \(clientID) in project \(project)",
                              comment: "The chosen OAuth client is valid. First value is the client ID, second the Google Cloud project")
            }
            return String(localized: "Desktop app client \(clientID)",
                          comment: "The chosen OAuth client is valid. The value is the client ID")
        case .webClient:
            return String(localized: "This is a \"Web application\" client. DriveSync needs a \"Desktop app\" client; create one of that type and download its JSON.",
                          comment: "The chosen OAuth client is of the wrong type")
        case .invalid(let reason):
            return reason
        }
    }
}
