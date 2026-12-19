import SwiftUI
struct B: View {
    var body: some View {
        VStack {
            Button("declared") { }.harnessControl(id: "b.ok") { }
            Slider(value: .constant(0.5))
                .padding()
            Text("orphan").harnessControl(id: "b.orphan") { }
            Button("dup") { }.harnessControl(id: "b.ok") { }
            Picker("p", selection: .constant(1)) { Text("1").tag(1) }
            Text("tap").onTapGesture { }
        }
    }
}
