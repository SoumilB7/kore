import Foundation

/// `kore remind`: a chat's one reminder, set or cleared (this chat's unless one is named), or every
/// open chat's listed.
enum Remind {
    typealias Object = AgentTools.Object

    static let usage = "[<chat>] --in 45m | --at 17:30 [--note \"…\"] | [<chat>] --clear | (none: the list)"

    static func fits(_ o: Reads.Options) -> Bool {
        let setting = o.after != nil || o.at != nil
        if o.clear { return !setting && o.note == nil && o.positional.count <= 1 }
        if !setting { return o.note == nil && o.positional.isEmpty }
        return o.positional.count <= 1
    }

    static func run(_ client: any AgentCalls, _ o: Reads.Options) throws(AgentFailure) {
        let chat = o.positional.first ?? "."
        let data: Object
        if o.clear {
            data = try client.run("chat.unremind", ["chat": chat])
        } else if o.after != nil || o.at != nil {
            var args: Object = ["chat": chat]
            if let after = o.after { args["after"] = after }
            if let at = o.at { args["at"] = at }
            if let note = o.note { args["note"] = note }
            data = try client.run("chat.remind", args)
        } else {
            data = try client.run("reminders.list")
            if o.json { return Reads.printJSON(data) }
            let rows = data["reminders"] as? [Object] ?? []
            if rows.isEmpty { return Reads.say("No reminders.") }
            for row in rows {
                let by = row["by"] as? String ?? "you"
                let note = (row["note"] as? String).map { "  " + Reads.oneLine($0) } ?? ""
                Reads.say("\(Reads.str(row["short"]))  \(Reads.str(row["shown"])) (\(Reads.str(row["due"])))  \(Reads.oneLine(Reads.str(row["title"])))  · set by \(by)" + note)
            }
            return
        }
        if o.json { return Reads.printJSON(data) }
        Reads.say(Reads.str(data["message"]))
    }
}
