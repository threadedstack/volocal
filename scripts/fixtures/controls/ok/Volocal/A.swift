import SwiftUI
struct A: View {
    @State var t = ""
    var body: some View {
        VStack {
            // Button { } is only a comment
            Text("Toggle { not a control }")
            Button("x") { }.buttonStyle(.plain).harnessControl(id: "a.x") { }
            TextField("t", text: $t).textFieldStyle(.roundedBorder).harnessControl(id: "a.t", text: $t)
            Toggle(isOn: .constant(true)) { Text("l") }
                .padding()
                .harnessControl(id: "a.toggle") { }
            Menu { Text("i") } label: { Text("m") }
                .harnessControl(id: "a.menu") { }
        }
    }
}
