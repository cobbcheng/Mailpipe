import Foundation
import MailpipeCore
#if os(macOS)
import AppKit
#endif

public enum IdentityQueryError: Error, Codable, Equatable, Sendable { case invalidScope, automation(Int), invalidResult }

/// Production read-only identity resolution. A match includes full normalized RFC822 source,
/// so a Message-ID collision cannot authorize unrelated content.
@MainActor
public enum AppleMailReplyIdentity {
    public struct Match: Sendable, Codable { public let accountID: String; public let localID: String; public let source: String }
    public struct MailboxChoice: Sendable, Codable {
        public let accountID: String
        public let accountName: String
        public let path: [String]
    }
    private static let mailboxPathScript = """
    on pathForBox(box)
        set parts to {}
        set currentBox to box
        tell application id "com.apple.mail"
            repeat 33 times
                set parts to {name of currentBox as text} & parts
                try
                    set parentBox to container of currentBox
                on error errorMessage number errorNumber
                    if errorNumber is -1728 then return parts
                    error errorMessage number errorNumber
                end try
                if parentBox is missing value then return parts
                set currentBox to parentBox
            end repeat
        end tell
        error "Mailbox hierarchy too deep" number -2700
    end pathForBox
    """
    public static let catalogScript = """
    \(mailboxPathScript)
    on listMailboxes()
        set rows to {}
        with timeout of 15 seconds
            tell application id "com.apple.mail"
                set inboxes to every mailbox of inbox
                repeat with box in inboxes
                    set acct to account of box
                    if acct is not missing value then
                        set end of rows to {id of acct as text, name of acct as text, my pathForBox(box)}
                    end if
                end repeat
            end tell
        end timeout
        return rows
    end listMailboxes
    """
    public static func inboxes() throws -> [MailboxChoice] {
#if !os(macOS)
        throw IdentityQueryError.invalidResult
#else
        let result = try call(source: catalogScript, handler: "listMailboxes", arguments: [])
        var choices: [MailboxChoice] = []
        guard result.numberOfItems <= 2000 else { throw IdentityQueryError.invalidResult }
        for index in 0..<result.numberOfItems {
            guard let row = result.atIndex(index + 1), row.numberOfItems == 3,
                  let accountID = row.atIndex(1)?.stringValue, !accountID.isEmpty,
                  let accountName = row.atIndex(2)?.stringValue,
                  let parts = row.atIndex(3), parts.numberOfItems > 0, parts.numberOfItems <= 33 else { throw IdentityQueryError.invalidResult }
            var path: [String] = []
            for i in 0..<parts.numberOfItems {
                guard let name = parts.atIndex(i + 1)?.stringValue, !name.isEmpty else { throw IdentityQueryError.invalidResult }
                path.append(name)
            }
            choices.append(MailboxChoice(accountID: accountID, accountName: accountName, path: path))
        }
        return choices
#endif
    }
    // 4194304 matches MailBodyLimits.rawCeiling.
    public static let scriptSource = """
    \(mailboxPathScript)
    on resolveReply(accountID, mailboxName, targetID, expectedSubject, firstMatch, mailboxPath)
        with timeout of 15 seconds
            tell application id "com.apple.mail"
                set accountsFound to every account whose id is accountID
                if (count of accountsFound) is not 1 then return {"unresolved"}
                set chosenAccount to item 1 of accountsFound
                set folders to {}
                if (count of mailboxPath) is 0 then
                    set folders to every mailbox of chosenAccount whose name is mailboxName
                else
                    repeat with candidate in every mailbox of chosenAccount
                        if (my pathForBox(candidate)) is mailboxPath then set end of folders to contents of candidate
                    end repeat
                end if
                if (count of folders) is not 1 then return {"unresolved"}
                set selectedBox to item 1 of folders
                set hits to every message of selectedBox whose message id is targetID
                if (count of hits) is 0 then return {"unresolved"}
                if firstMatch is not "yes" and (count of hits) is not 1 then return {"unresolved"}
                set hit to item 1 of hits
                if (subject of hit) is not expectedSubject then return {"unresolved"}
                if (id of account of mailbox of hit) is not accountID then return {"unresolved"}
                if (junk mail status of hit) then return {"unresolved"}
                set rawSource to source of hit
                if (count of characters of rawSource) > 4194304 then return {"messageTooLarge"}
                return {"unique", id of chosenAccount as text, id of hit as text, rawSource}
            end tell
        end timeout
    end resolveReply
    """
    public static let junkOrTrashScript = """
    on collectBoxes(topBox)
        tell application id "com.apple.mail"
            set boxes to {}
            try
                set boxes to every mailbox of topBox
            on error errorMessage number errorNumber
                if errorNumber is -1743 or errorNumber is -1712 then error errorMessage number errorNumber
            end try
            if (count of boxes) is 0 then return {topBox}
            return boxes
        end tell
    end collectBoxes

    on classifyJunkOrTrash(targetIDs, expectedSubjects)
        set results to {}
        set totalCount to count of targetIDs
        if totalCount is 0 then return results
        script BoxView
            property ids : {}
            property subjects : {}
            property junkFlags : {}
            property deletedFlags : {}
        end script
        with timeout of 15 seconds
            tell application id "com.apple.mail"
                set inboxBoxes to my collectBoxes(inbox)
                set junkBoxes to my collectBoxes(junk mailbox)
                set trashBoxes to my collectBoxes(trash mailbox)
                set excludedBoxes to junkBoxes & trashBoxes

                set excludedFlags to {}
                set activeFlags to {}
                repeat totalCount times
                    set end of excludedFlags to false
                    set end of activeFlags to false
                end repeat
                set anyExcluded to false

                -- Pass 1: Single-pass bulk ID fetch per Junk/Trash mailbox (O(mailboxes) Apple Events).
                repeat with box in excludedBoxes
                    set currentBox to contents of box
                    set BoxView's ids to {}
                    try
                        set BoxView's ids to message id of every message of currentBox
                    on error errorMessage number errorNumber
                        if errorNumber is -1743 or errorNumber is -1712 then error errorMessage number errorNumber
                    end try
                    set msgCount to count of BoxView's ids
                    if msgCount > 0 then
                        set subjectsLoaded to false
                        set subjectsAligned to false
                        repeat with idx from 1 to totalCount
                            if not (item idx of excludedFlags) then
                                set targetID to item idx of targetIDs
                                if BoxView's ids contains targetID then
                                    if not subjectsLoaded then
                                        set subjectsLoaded to true
                                        set BoxView's subjects to {}
                                        try
                                            set BoxView's subjects to subject of every message of currentBox
                                        on error errorMessage number errorNumber
                                            if errorNumber is -1743 or errorNumber is -1712 then error errorMessage number errorNumber
                                        end try
                                        set subjectsAligned to ((count of BoxView's subjects) is msgCount)
                                    end if
                                    if subjectsAligned then
                                        set expectedSubject to item idx of expectedSubjects
                                        repeat with pos from 1 to msgCount
                                            if (item pos of BoxView's ids) is targetID and (item pos of BoxView's subjects) is expectedSubject then
                                                set item idx of excludedFlags to true
                                                set anyExcluded to true
                                                exit repeat
                                            end if
                                        end repeat
                                    end if
                                end if
                            end if
                        end repeat
                    end if
                end repeat

                -- Pass 2: Single-pass check for junk/deleted messages still inside Inbox.
                repeat with box in inboxBoxes
                    set currentBox to contents of box
                    set BoxView's ids to {}
                    try
                        set BoxView's ids to message id of (every message of currentBox whose junk mail status is true or deleted status is true)
                    on error errorMessage number errorNumber
                        if errorNumber is -1743 or errorNumber is -1712 then error errorMessage number errorNumber
                    end try
                    set msgCount to count of BoxView's ids
                    if msgCount > 0 then
                        set subjectsLoaded to false
                        set subjectsAligned to false
                        repeat with idx from 1 to totalCount
                            if not (item idx of excludedFlags) then
                                set targetID to item idx of targetIDs
                                if BoxView's ids contains targetID then
                                    if not subjectsLoaded then
                                        set subjectsLoaded to true
                                        set BoxView's subjects to {}
                                        try
                                            set BoxView's subjects to subject of (every message of currentBox whose junk mail status is true or deleted status is true)
                                        on error errorMessage number errorNumber
                                            if errorNumber is -1743 or errorNumber is -1712 then error errorMessage number errorNumber
                                        end try
                                        set subjectsAligned to ((count of BoxView's subjects) is msgCount)
                                    end if
                                    if subjectsAligned then
                                        set expectedSubject to item idx of expectedSubjects
                                        repeat with pos from 1 to msgCount
                                            if (item pos of BoxView's ids) is targetID and (item pos of BoxView's subjects) is expectedSubject then
                                                set item idx of excludedFlags to true
                                                set anyExcluded to true
                                                exit repeat
                                            end if
                                        end repeat
                                    end if
                                end if
                            end if
                        end repeat
                    end if
                end repeat

                -- Pass 3: Only when a query matched Junk/Trash/deleted, confirm no active copy remains in Inbox.
                set inboxAuditConsistent to true
                if anyExcluded then
                    repeat with box in inboxBoxes
                        set currentBox to contents of box
                        set BoxView's ids to {}
                        try
                            set BoxView's ids to message id of every message of currentBox
                        on error errorMessage number errorNumber
                            if errorNumber is -1743 or errorNumber is -1712 then error errorMessage number errorNumber
                            set inboxAuditConsistent to false
                        end try
                        set msgCount to count of BoxView's ids
                        if msgCount > 0 then
                            set detailsLoaded to false
                            set detailsAligned to false
                            repeat with idx from 1 to totalCount
                                if (item idx of excludedFlags) and not (item idx of activeFlags) then
                                    set targetID to item idx of targetIDs
                                    if BoxView's ids contains targetID then
                                        if not detailsLoaded then
                                            set detailsLoaded to true
                                            set BoxView's subjects to {}
                                            set BoxView's junkFlags to {}
                                            set BoxView's deletedFlags to {}
                                            try
                                                set BoxView's subjects to subject of every message of currentBox
                                                set BoxView's junkFlags to junk mail status of every message of currentBox
                                                set BoxView's deletedFlags to deleted status of every message of currentBox
                                            on error errorMessage number errorNumber
                                                if errorNumber is -1743 or errorNumber is -1712 then error errorMessage number errorNumber
                                            end try
                                            set detailsAligned to ((count of BoxView's subjects) is msgCount and (count of BoxView's junkFlags) is msgCount and (count of BoxView's deletedFlags) is msgCount)
                                        end if
                                        if not detailsAligned then
                                            -- Fail open if a concurrent mailbox update shifted list indices mid-read.
                                            set item idx of activeFlags to true
                                        else
                                            set expectedSubject to item idx of expectedSubjects
                                            repeat with pos from 1 to msgCount
                                                if (item pos of BoxView's ids) is targetID and (item pos of BoxView's subjects) is expectedSubject then
                                                    if not (item pos of BoxView's junkFlags) and not (item pos of BoxView's deletedFlags) then
                                                        set item idx of activeFlags to true
                                                        exit repeat
                                                    end if
                                                end if
                                            end repeat
                                        end if
                                    end if
                                end if
                            end repeat
                        end if
                    end repeat
                end if

                repeat with idx from 1 to totalCount
                    if item idx of activeFlags then
                        set end of results to "active"
                    else if (item idx of excludedFlags) and inboxAuditConsistent then
                        set end of results to "junkOrTrash"
                    else
                        set end of results to "unknown"
                    end if
                end repeat
            end tell
        end timeout
        return results
    end classifyJunkOrTrash
    """
    public static func classifyJunkOrTrash(_ queries: [MailMessageLookup]) throws -> [MailMailboxDisposition] {
#if !os(macOS)
        throw IdentityQueryError.invalidResult
#else
        if queries.isEmpty { return [] }
        guard queries.count <= 200,
              queries.allSatisfy({ !$0.messageID.isEmpty && $0.messageID.utf8.count <= 998 && $0.subject.utf8.count <= 2_048 }) else {
            throw IdentityQueryError.invalidScope
        }
        // Never launch Apple Mail just to check mailbox status.
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").isEmpty else {
            return Array(repeating: .unknown, count: queries.count)
        }
        let ids = NSAppleEventDescriptor.list()
        let subjects = NSAppleEventDescriptor.list()
        for (index, query) in queries.enumerated() {
            ids.insert(NSAppleEventDescriptor(string: query.messageID), at: index + 1)
            subjects.insert(NSAppleEventDescriptor(string: query.subject), at: index + 1)
        }
        let result = try callDescriptors(source: junkOrTrashScript, handler: "classifyJunkOrTrash", arguments: [ids, subjects])
        return try decodeDispositions(result, expectedCount: queries.count)
#endif
    }
    public static func resolve(accountID: String, mailboxName: String, messageID: String, subject: String, mailboxPath: [String]? = nil, firstMatch: Bool = false) throws -> Match? {
#if !os(macOS)
        throw IdentityQueryError.invalidResult
#else
        let values = [accountID, mailboxName, messageID, subject]
        guard values.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 2_048 }) else { throw IdentityQueryError.invalidScope }
        let path = mailboxPath ?? []
        guard (mailboxPath == nil || !path.isEmpty), path.count <= 33, path.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 2048 }) else { throw IdentityQueryError.invalidScope }
        let result = try call(source: scriptSource, handler: "resolveReply", arguments: values + [firstMatch ? "yes" : "no"], path: path)
        return try decodeMatch(result, accountID: accountID)
#endif
    }
#if os(macOS)
    static func decodeDispositions(_ result: NSAppleEventDescriptor, expectedCount: Int) throws -> [MailMailboxDisposition] {
        guard result.numberOfItems == expectedCount else { throw IdentityQueryError.invalidResult }
        var output: [MailMailboxDisposition] = []
        output.reserveCapacity(expectedCount)
        for index in 0..<expectedCount {
            guard let raw = result.atIndex(index + 1)?.stringValue,
                  let disposition = MailMailboxDisposition(rawValue: raw) else {
                throw IdentityQueryError.invalidResult
            }
            output.append(disposition)
        }
        return output
    }
    static func decodeMatch(_ result: NSAppleEventDescriptor, accountID: String) throws -> Match? {
        if result.atIndex(1)?.stringValue == MailBodyRejection.messageTooLarge.rawValue {
            guard result.numberOfItems == 1 else { throw IdentityQueryError.invalidResult }
            throw MailBodyRejection.messageTooLarge
        }
        guard result.atIndex(1)?.stringValue == "unique", result.numberOfItems == 4,
              let account = result.atIndex(2)?.stringValue, account == accountID,
              let local = result.atIndex(3)?.stringValue,
              let source = result.atIndex(4)?.stringValue else { return nil }
        guard source.utf8.count <= MailBodyLimits.rawCeiling else { throw MailBodyRejection.messageTooLarge }
        return Match(accountID: account, localID: local, source: source)
    }
    private static func call(source: String, handler: String, arguments: [String], path: [String]? = nil) throws -> NSAppleEventDescriptor {
        var descriptors = arguments.map { NSAppleEventDescriptor(string: $0) }
        if let path {
            let parts = NSAppleEventDescriptor.list()
            for (index, value) in path.enumerated() { parts.insert(NSAppleEventDescriptor(string: value), at: index + 1) }
            descriptors.append(parts)
        }
        return try callDescriptors(source: source, handler: handler, arguments: descriptors)
    }
    private static func callDescriptors(source: String, handler: String, arguments: [NSAppleEventDescriptor]) throws -> NSAppleEventDescriptor {
        guard let script = NSAppleScript(source: source) else { throw IdentityQueryError.invalidResult }
        let event = NSAppleEventDescriptor(eventClass: 0x61736372, eventID: 0x70736272, targetDescriptor: nil, returnID: -1, transactionID: 0)
        event.setParam(NSAppleEventDescriptor(string: handler), forKeyword: 0x736E616D)
        let list = NSAppleEventDescriptor.list()
        for (index, value) in arguments.enumerated() { list.insert(value, at: index + 1) }
        event.setParam(list, forKeyword: 0x2D2D2D2D)
        var error: NSDictionary?
        let result = script.executeAppleEvent(event, error: &error)
        if let error { throw IdentityQueryError.automation((error[NSAppleScript.errorNumber] as? Int) ?? -1) }
        return result
    }
#endif
}
