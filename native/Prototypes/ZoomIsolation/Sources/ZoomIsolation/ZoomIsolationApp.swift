import SwiftUI
import UIKit

@main
struct ZoomIsolationApp: App {
    var body: some Scene {
        WindowGroup { ProbeRoot() }
    }
}

private struct ProbeMode {
    let arguments = ProcessInfo.processInfo.arguments
    var usesTable: Bool { arguments.contains("--uikit-table") }
    var usesTab: Bool { arguments.contains("--tab") }
    var usesAutomaticTransition: Bool { arguments.contains("--automatic") }
    var usesHardEdge: Bool { arguments.contains("--hard-edge") }
    var usesInlineTitle: Bool { arguments.contains("--inline-title") }
    var usesCustomZoom: Bool { arguments.contains("--custom-zoom") }
    var usesHosting: Bool { arguments.contains("--hosting") }
    var label: String {
        let list = usesTable ? "UIKit table" : "SwiftUI List"
        let transition = usesAutomaticTransition ? "automatic" : "zoom"
        let edge = usesHardEdge ? "hard" : "automatic"
        let title = usesInlineTitle ? "inline" : "large"
        return "\(list) · \(transition) · \(edge) edge · \(title) title · tab \(usesTab ? "on" : "off")"
    }
}

private struct ProbeRoot: View {
    private let mode = ProbeMode()
    @State private var path: [Int] = []
    @Namespace private var namespace

    var body: some View {
        if mode.usesCustomZoom {
            CustomZoomRoot(hosting: mode.usesHosting)
        } else if mode.usesTab {
            TabView {
                stack.tabItem { Label("Library", systemImage: "books.vertical") }
                Text("Synthetic second tab")
                    .tabItem { Label("Other", systemImage: "gearshape") }
            }
        } else {
            stack
        }
    }

    @ViewBuilder private var stack: some View {
        NavigationStack(path: $path) {
            Group {
                if mode.usesTable {
                    FeedTable(namespace: namespace) { path.append($0) }
                } else {
                    List(1...40, id: \.self) { item in
                        Button { path.append(item) } label: {
                            FeedRow(item: item, namespace: namespace)
                        }
                        .buttonStyle(.plain)
                        .listRowSeparator(.hidden)
                    }
                }
            }
            .navigationTitle("Library")
            .navigationBarTitleDisplayMode(mode.usesInlineTitle ? .inline : .large)
            .modifier(ProbeEdgeStyle(hard: mode.usesHardEdge))
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationDestination(for: Int.self) { item in
                DetailView(item: item, modeLabel: mode.label, hardEdge: mode.usesHardEdge)
                    .navigationTransition(transition(for: item))
            }
        }
    }

    private func transition(for item: Int) -> AnyNavigationTransition {
        if mode.usesAutomaticTransition { return AnyNavigationTransition(.automatic) }
        return AnyNavigationTransition(.zoom(sourceID: item, in: namespace))
    }
}

private struct ProbeEdgeStyle: ViewModifier {
    let hard: Bool

    func body(content: Content) -> some View {
        if hard {
            content.scrollEdgeEffectStyle(.hard, for: .top)
        } else {
            content
        }
    }
}

struct FeedRow: View {
    let item: Int
    let namespace: Namespace.ID

    var body: some View {
        HStack(spacing: 16) {
            Cover(item: item)
                .accessibilityIdentifier("cover-\(item)")
                .matchedTransitionSource(id: item, in: namespace)
            VStack(alignment: .leading, spacing: 8) {
                Text("Synthetic gallery \(item)")
                    .font(.headline)
                    .foregroundStyle(.primary)
                Text("Only the cover is a matched source")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("No network · no production code")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 12))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

private struct Cover: View {
    let item: Int

    var body: some View {
        CoverViewBridge(item: item)
            .frame(width: 96, height: 120)
    }
}

private struct CoverViewBridge: UIViewRepresentable {
    let item: Int

    func makeUIView(context: Context) -> CoverView {
        let view = CoverView(frame: .zero)
        view.accessibilityIdentifier = "cover-\(item)"
        return view
    }

    func updateUIView(_ view: CoverView, context: Context) {
        view.item = item
        view.accessibilityIdentifier = "cover-\(item)"
    }
}

struct DetailView: View {
    let item: Int
    let modeLabel: String
    let hardEdge: Bool
    var accessoryOpacity: Double = 1

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                HStack(spacing: 16) {
                    Cover(item: item)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Synthetic gallery \(item)").font(.headline)
                        Text("Default native interactive transition").font(.subheadline)
                        Text(modeLabel).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .opacity(accessoryOpacity)
                .padding(12)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 12))

                ForEach(1...12, id: \.self) { section in
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                        .frame(height: 100)
                        .overlay { Text("Synthetic detail section \(section)").foregroundStyle(.secondary) }
                }
                .opacity(accessoryOpacity)
            }
            .padding(12)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("Detail")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ShareLink(item: "Synthetic gallery \(item)")
        }
        .modifier(ProbeEdgeStyle(hard: hardEdge))
    }
}

struct FeedTable: UIViewControllerRepresentable {
    let namespace: Namespace.ID
    let open: @MainActor (Int) -> Void

    func makeUIViewController(context: Context) -> FeedTableController {
        let controller = FeedTableController(namespace: namespace, open: open)
        controller.environment = context.environment
        return controller
    }

    func updateUIViewController(_ controller: FeedTableController, context: Context) {
        controller.environment = context.environment
    }
}

@MainActor
final class FeedTableController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private let table = UITableView(frame: .zero, style: .plain)
    private let namespace: Namespace.ID
    private let open: (Int) -> Void
    var environment: EnvironmentValues?

    init(namespace: Namespace.ID, open: @escaping (Int) -> Void) {
        self.namespace = namespace
        self.open = open
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            table.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            table.topAnchor.constraint(equalTo: view.topAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        table.contentInsetAdjustmentBehavior = .always
        table.alwaysBounceVertical = true
        table.backgroundColor = .systemGroupedBackground
        table.separatorStyle = .none
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = 156
        table.dataSource = self
        table.delegate = self
        table.register(UITableViewCell.self, forCellReuseIdentifier: "feed")
        setContentScrollView(table, for: [.top, .bottom])
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        navigationController?.topViewController?.setContentScrollView(table, for: .top)
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { 40 }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "feed", for: indexPath)
        let item = indexPath.row + 1
        let open = self.open
        let namespace = self.namespace
        guard let environment = self.environment else {
            cell.contentConfiguration = nil
            return cell
        }
        cell.contentConfiguration = UIHostingConfiguration {
            Button { open(item) } label: {
                FeedRow(item: item, namespace: namespace)
            }
            .buttonStyle(.plain)
            .environment(\.self, environment)
        }
        .margins(.all, 0)
        cell.selectionStyle = .none
        return cell
    }
}
