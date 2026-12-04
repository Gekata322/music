//
//  Data+Base64URL.swift
//  Music
//

import Foundation

extension Data {
    /// base64url (RFC 4648 §5) без padding — формат code_verifier / code_challenge / state.
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
