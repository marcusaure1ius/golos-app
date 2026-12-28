import SwiftUI

/// Shared production navigation used by the isolated synthetic composition too.
struct ProjectMemoryOpenButton: View {
    var title = "Память проекта"
    var systemImage = "text.book.closed"
    var identifier = "meeting.memory"
    let action: () -> Void

    var body: some View {
        Button(action: action) { Label(title, systemImage: systemImage) }
            .buttonStyle(GhostButton())
            .accessibilityIdentifier(identifier)
    }
}

extension View {
    @ViewBuilder
    func projectMemoryRoute<Memory: View>(isPresented: Bool, @ViewBuilder memory: () -> Memory) -> some View {
        if isPresented { memory() } else { self }
    }

    func projectMemoryInspector<Panel: View>(isPresented: Binding<Bool>, @ViewBuilder panel: @escaping () -> Panel) -> some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let side = ProjectMemoryLayout.panelWidth(in: width)
            let visible = isPresented.wrappedValue
            let cover = visible && side == width
            ZStack(alignment: .trailing) {
                // Keep the transcript and player alive when the window narrows.
                // The covered view must not keep focus or receive keyboard events.
                self.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.trailing, visible && !cover ? side + 1 : 0)
                    .disabled(cover).accessibilityHidden(cover).opacity(cover ? 0 : 1)
                if visible {
                    HStack(spacing: 0) {
                        if !cover { Divider() }
                        VStack(alignment: .leading, spacing: 0) {
                            HStack {
                                Button { isPresented.wrappedValue = false } label: {
                                    if cover { Label("Ко встрече", systemImage: "arrow.left") }
                                    else { Image(systemName: "xmark").frame(width: 24, height: 24) }
                                }.buttonStyle(.plain)
                                    .modifier(GButtonFeedback(kind: .toolbar(selected: false), pressed: false))
                                    .help(cover ? "Вернуться ко встрече" : "Закрыть память проекта")
                                    .accessibilityLabel(cover ? "Ко встрече" : "Закрыть память проекта")
                                Spacer()
                            }.padding(.horizontal, 24).padding(.top, 14)
                            panel().frame(maxWidth: .infinity, maxHeight: .infinity)
                        }.frame(width: side)
                    }
                }
            }.frame(width: width, height: proxy.size.height)
        }
    }
}

nonisolated enum ProjectMemoryLayout {
    /// A side panel needs 380 pt, and transcript actions need at least 554 pt.
    static func panelWidth(in width: CGFloat) -> CGFloat {
        guard width >= 935 else { return width }
        return min(460, max(380, width - 555))
    }
}
