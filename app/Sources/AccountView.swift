import SwiftUI

/// Login: Folding@home user name, team and passkey (all sent with each work request).
struct AccountView: View {
    @EnvironmentObject var e: Engine
    @State private var user = ""
    @State private var team = ""
    @State private var passkey = ""
    @State private var cause = "any"
    @State private var fahID = ""
    @State private var gpuID = ""
    @State private var saved = false

    static let causes = ["any", "alzheimers", "cancer", "huntingtons", "parkinsons", "influenza", "diabetes", "covid-19"]

    var teamValid: Bool { team.isEmpty || (Int(team).map { $0 >= 0 } ?? false) }
    var draft: Account {
        Account(user: user.trimmingCharacters(in: .whitespaces), team: Int(team) ?? 0,
                passkey: passkey.trimmingCharacters(in: .whitespaces).lowercased(), cause: cause)
    }
    var userValid: Bool { !draft.user.isEmpty && !draft.user.contains(where: { $0.isWhitespace }) }
    var canSave: Bool { userValid && teamValid && draft.passkeyValid && draft != e.account }

    var body: some View {
        Form {
            Section {
                TextField("User name", text: $user)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                if !user.isEmpty && !userValid { Text("User names cannot contain spaces.").font(.caption).foregroundColor(.red) }
                TextField("Team number (0 = no team)", text: $team).keyboardType(.numberPad)
                if !teamValid { Text("The team is a number, for example 2866.").font(.caption).foregroundColor(.red) }
                TextField("Passkey (optional)", text: $passkey)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().font(.body.monospaced())
                if !draft.passkeyValid { Text("A passkey is 32 hexadecimal characters.").font(.caption).foregroundColor(.red) }
                Picker("Cause", selection: $cause) {
                    ForEach(Self.causes, id: \.self) { Text($0 == "any" ? "Any disease" : $0.capitalized).tag($0) }
                }
            } header: { Text("Folding@home identity") } footer: {
                Text("Points for finished work units go to this user and team. The passkey (account hash) links your points to you and unlocks the quick-return bonus; get one at apps.foldingathome.org/getpasskey.")
            }
            Section {
                Button(saved ? "Saved" : "Save") {
                    e.account = draft
                    logI("account", "account set to user \(draft.user), team \(draft.team), passkey \(draft.passkey.isEmpty ? "none" : "set"), cause \(draft.cause)")
                    saved = true
                }.disabled(!canSave)
                if let link = URL(string: "https://apps.foldingathome.org/getpasskey") {
                    Link("Get a passkey", destination: link)
                }
            }
            Section {
                LabeledContent("F@H ID", value: fahID.isEmpty ? "created on first request" : fahID)
                    .font(.caption.monospaced()).textSelection(.enabled)
                if GPUFolding.supported || !gpuID.isEmpty {
                    LabeledContent("GPU F@H ID", value: gpuID.isEmpty ? "created on first GPU request" : gpuID)
                        .font(.caption.monospaced()).textSelection(.enabled)
                }
                LabeledContent("Supported cores", value: (CoreInfo.cpu.map { "\($0.name) (CPU)" } + CoreInfo.gpu.map { "\($0.name) (GPU)" }).joined(separator: ", "))
            } header: { Text("This device") } footer: {
                Text(!GPUFolding.supported ? GPUFolding.unsupportedText : "GPU work uses a second identity, because Folding@home's GPU cores only exist for Windows and Linux PCs. Both identities use the user, team and passkey above.")
            }
        }
        .navigationTitle("Account")
        .onAppear {
            let a = e.account
            user = a.user; team = a.team == 0 && a.user.isEmpty ? "" : "\(a.team)"; passkey = a.passkey; cause = a.cause
            if !Self.causes.contains(cause) { cause = "any" }
            fahID = Identity.shared.fahID
            if Identity.gpu.exists { Identity.gpu.load(); gpuID = Identity.gpu.fahID }
        }
        .onChange(of: draft) { saved = false }
    }
}
