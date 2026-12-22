import SwiftUI

struct Preferences: View {
    let current: Object
    let paths: Object
    let ja: Bool
    let finish: (Object?) -> Void
    @State private var values: [String:String]
    @State private var page = 0
    private let keys = ["data","recordings","drafts","snapshots","notes","speakers","cache"]
    init(current: Object, paths: Object, ja: Bool, finish: @escaping (Object?)->Void) {
        self.current = current
        self.paths = paths
        self.ja = ja
        self.finish = finish
        var initial = current["paths"] as? [String:String] ?? [:]
        for k in ["language","locale","retention_days","max_gb","model"] { initial[k] = text(current[k]) }
        _values = State(initialValue: initial)
    }
    func t(_ en:String, _ jp:String)->String { ja ? jp : en }
    func binding(_ key:String)->Binding<String> {
        Binding(get:{values[key] ?? ""},set:{values[key]=$0})
    }
    func save() {
        var c = current
        for k in ["language","locale","model"] { c[k] = values[k] }
        for k in ["retention_days","max_gb"] { c[k] = Int(values[k] ?? "") ?? 0 }
        var p = [String:String]()
        for k in keys { p[k+"_dir"] = values[k+"_dir"] ?? "" }
        c["paths"] = p
        finish(c)
    }
    var body: some View {
        VStack(spacing:16) {
            Picker("",selection:$page) {
                Text(t("General","一般")).tag(0)
                Text(t("Storage","保存先")).tag(1)
                Text(t("Listening","聴取")).tag(2)
            }.pickerStyle(.segmented).labelsHidden()
            if page == 0 {
                Form {
                    Section(t("Menu bar","メニューバー")) {
                        Picker(t("Language","表示言語"),selection:binding("language")) {
                            Text(t("System","システム")).tag("system")
                            Text("English").tag("en")
                            Text("日本語").tag("ja")
                        }
                    }
                    Section(t("Local transcription","ローカル下書き")) {
                        TextField(t("Speech locale","認識言語"),text:binding("locale"),prompt:Text("ja-JP / en-US"))
                        Text(t("Use an explicit locale supported by Apple Speech. The first transcription can download language assets.", "Apple Speech 対応の言語を指定します。初回は言語データをダウンロードする場合があります。")).font(.callout).foregroundStyle(.secondary)
                    }
                    Section(t("Rolling recordings","常時録音")) {
                        TextField(t("Retention (days)","保持日数"),text:binding("retention_days"))
                        TextField(t("Maximum size (GB)","容量上限 (GB)"),text:binding("max_gb"))
                    }
                }.formStyle(.grouped)
            } else if page == 1 {
                let labels = ja ? ["基本","録音","下書き","退避音声","ノート","話者音源","キャッシュ"] : ["Base","Recordings","Drafts","Snapshots","Notes","Speakers","Cache"]
                Text(t("Blank fields inherit defaults. Use private folders. Existing files stay where they are.", "空欄は既定値を使用します。所有者専用のフォルダを選んでください。既存データは移動しません。")).font(.callout).foregroundStyle(.secondary).frame(maxWidth:.infinity,alignment:.leading)
                Grid(alignment:.leading,horizontalSpacing:12,verticalSpacing:12) {
                    ForEach(Array(keys.enumerated()),id:\.offset) { index,k in
                        GridRow {
                            Text(labels[index])
                            TextField("",text:binding(k+"_dir"),prompt:Text(k == "data" ? "~/Library/Application Support/agent-listen" : text(paths[k]))).textFieldStyle(.roundedBorder)
                            Button {
                                let panel=NSOpenPanel()
                                panel.canChooseDirectories=true
                                panel.canChooseFiles=false
                                panel.canCreateDirectories=true
                                if panel.runModal() == .OK { values[k+"_dir"] = panel.url?.path }
                            } label: { Image(systemName:"folder") }.help(t("Choose directory","フォルダ選択"))
                        }
                    }
                }
            } else {
                Form {
                    Section(t("Delegated listening","委譲聴取")) {
                        TextField(t("Codex model","Codex モデル"),text:binding("model"))
                        Text(t("Direct listening uses the active session. Delegated listening needs an authenticated Codex CLI with audio support.", "直接聴取には現在のセッションを使います。委譲には音声入力に対応した認証済み Codex CLI が必要です。")).foregroundStyle(.secondary)
                    }
                    Section(t("What leaves this Mac","モデルに渡る情報")) {
                        Text(t("Recording and indexing run locally. Queries can send draft excerpts, notes, original audio, selected speaker references and glossary terms to a model. Only process authorized material.", "録音と下書き作成はローカルで行います。検索・聴取時には下書き断片、ノート、抜粋音声、選んだ話者音源、用語がモデルに渡ります。許可された範囲で利用してください。"))
                    }
                }.formStyle(.grouped)
            }
            Spacer(minLength:0)
            HStack {
                Spacer()
                Button(t("Cancel","キャンセル")) { finish(nil) }.keyboardShortcut(.cancelAction)
                Button(t("Save","保存")) { save() }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width:620,height:470)
    }
}
