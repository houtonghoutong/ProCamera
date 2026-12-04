import SwiftUI

struct DiagnosticsPanel: View {
    let info: DiagnosticInfo
    @Binding var isExpanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button(action: { withAnimation { isExpanded.toggle() } }) {
                HStack(spacing: 4) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                    Text("诊断")
                        .font(.caption2.bold())
                }
                .foregroundColor(.white)
            }

            if isExpanded {
                Group {
                    diagRow("镜头", info.lensName)
                    diagRow("焦距", info.focalLength)
                    diagRow("ISO",  info.iso)
                    diagRow("快门", info.shutterSpeed)
                    diagRow("分辨率", info.photoResolution)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(8)
        .background(Color.black.opacity(0.55))
        .cornerRadius(8)
    }

    @ViewBuilder
    private func diagRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.caption2).foregroundColor(.gray)
            Spacer()
            Text(value).font(.caption2.monospacedDigit()).foregroundColor(.white)
        }
        .frame(minWidth: 160)
    }
}
