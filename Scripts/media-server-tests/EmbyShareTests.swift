// The parts of the synced setup that carry Emby: the server and libraries, how the request server
// is signed in to, and one profile's sign-in (Android EmbyShareTest).

import Foundation

func embyShareTests() {
    let account = SharedSetup.EmbyAccount(token: "token-secret", userId: "user-1", userName: "Sam", serverId: "8d3c", serverName: "Home Emby",
                                          address: "http://192.168.1.20:8096", libraries: ["b", "a"], seerrSession: "connect.sid=1")
    let part = SharedSetup.embyAccountEntry(account, changedAt: 7)
    eq(SharedSetup.embyAccount(part), account, "a sign-in comes back as it went")
    eq(part["libraries"] as? [String], ["a", "b"], "libraries go in order")
    check(!"\(account)".contains("secret") && !"\(account)".contains("192.168") && !"\(account)".contains("connect.sid"),
          "printing a sign-in shows no token, address or session")
    let plain = SharedSetup.EmbyAccount(token: "t", userId: "u", userName: "", serverId: "s", serverName: "Emby", address: "http://h:8096", libraries: nil)
    let small = SharedSetup.embyAccountEntry(plain, changedAt: 7)
    check(small["libraries"] == nil && small["seerrSession"] == nil, "nothing is sent for all libraries, or without a request server session")
    eq(SharedSetup.embyAccount(["token": "t", "userId": "u", "serverId": "s", "address": "http://h:8096", "changedAt": 1]), plain, "missing names have defaults")
    for field in ["token", "userId", "serverId", "address"] {
        var without = part
        without[field] = nil
        check(SharedSetup.embyAccount(without) == nil, "no sign-in without its \(field)")
        without[field] = " "
        check(SharedSetup.embyAccount(without) == nil, "nor with a blank \(field)")
    }
    check(SharedSetup.embyAccount(SharedSetup.removedEntry(changedAt: 5)) == nil, "a sign-out holds no account")

    check(SharedSetup.takes(remoteAt: 5, localAt: 4, signedInHere: true), "the newer sign-in is taken")
    check(!SharedSetup.takes(remoteAt: 4, localAt: 5, signedInHere: true), "an older one is not")
    check(!SharedSetup.takes(remoteAt: 5, localAt: 5, signedInHere: false), "nor the same one again")
    check(SharedSetup.takes(remoteAt: 0, localAt: 0, signedInHere: false), "anything is, where nothing was ever set up")
    check(!SharedSetup.takes(remoteAt: 0, localAt: 0, signedInHere: true), "but not over a sign-in")

    let choice = SharedSetup.Plex(serverId: "8d3c", serverName: "Home Emby", libraries: ["b", "a"])
    var doc: SharedSetup.Doc = [:]
    doc = SharedSetup.with(doc, part: SharedSetup.emby, value: SharedSetup.embyEntry(choice, changedAt: 9))
    doc = SharedSetup.with(doc, part: SharedSetup.seerr, value: SharedSetup.seerrEntry(url: "https://r.example.test", changedAt: 9))
    doc = SharedSetup.with(doc, part: SharedSetup.seerrSignIn, value: SharedSetup.seerrSignInEntry(kind: "Emby", changedAt: 9))
    eq(SharedSetup.embyOf(doc), choice, "the Emby choice")
    check(SharedSetup.plexOf(doc) == nil, "which is not Plex's")
    eq(SharedSetup.seerrKind(doc), "Emby", "how the request server is signed in to")
    // An older app moves the request server without saying how: the old kind no longer counts.
    let moved = SharedSetup.with(doc, part: SharedSetup.seerr, value: SharedSetup.seerrEntry(url: "https://q.example.test", changedAt: 10))
    check(SharedSetup.seerrKind(moved) == nil, "a kind older than the address is dropped")
    // An older app merging a document keeps the parts it does not know.
    let merged = SharedSetup.merge(doc, SharedSetup.with([:], part: SharedSetup.plex, value: SharedSetup.plexEntry(choice, changedAt: 3)))
    check(SharedSetup.embyOf(merged) == choice && SharedSetup.plexOf(merged) == choice, "each server's part stands by itself")

    // Parts a later app may add, in both documents: kept whole, whatever they hold, in either order.
    let older: SharedSetup.Doc = ["later": ["a": 1, "b": 2, "changedAt": 1], "flag": "x", "kind": "x"]
    let newer: SharedSetup.Doc = ["later": ["a": 3, "changedAt": 2], "flag": "y", "kind": ["changedAt": 2]]
    let one = SharedSetup.merge(older, newer), other = SharedSetup.merge(newer, older)
    check(NSDictionary(dictionary: one).isEqual(to: other), "the order of two documents does not matter for unknown parts")
    eq((one["later"] as? [String: Any])?["a"] as? Int, 3, "the newer change of an unknown part")
    eq((one["later"] as? [String: Any])?["b"] as? Int, 2, "with the fields only the older one has")
    eq(one["flag"] as? String, "y", "a part that is not an object is still one of the two")
}
