import Foundation
import Network
import SwiftUI
import UIKit

// MARK: - C Entrypoint

@_cdecl("LiquidGlassDylibInit")
public func LiquidGlassDylibInit() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
        Task { @MainActor in
            OverlayManager.shared.installIfNeeded()
        }
    }
}

// MARK: - Shared State & Local HTTP Bridge (127.0.0.1:47291)

@MainActor
final class GlassBridgeState: ObservableObject {
    @Published var isCollapsed: Bool = false {
        didSet { onToggleCollapse?(isCollapsed) }
    }
    @Published var speedEnabled: Bool = false {
        didSet { pushSnapshot() }
    }
    @Published var walkSpeed: Double = 32 {
        didSet { pushSnapshot() }
    }
    @Published var jumpPower: Double = 65 {
        didSet { pushSnapshot() }
    }

    var onToggleCollapse: ((Bool) -> Void)?

    func pushSnapshot() {
        let json = """
        {"speedEnabled":\(speedEnabled ? "true" : "false"),"walkSpeed":\(Int(walkSpeed.rounded())),"jumpPower":\(Int(jumpPower.rounded()))}
        """
        LocalHTTPBridge.shared.update(json: json)
    }
}

final class LocalHTTPBridge: @unchecked Sendable {
    static let shared = LocalHTTPBridge()

    private let lock = NSLock()
    private var latestJSON = #"{"speedEnabled":false,"walkSpeed":16,"jumpPower":50}"#
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "liquidglass.bridge.http")

    func update(json: String) {
        lock.lock()
        latestJSON = json
        lock.unlock()
    }

    private func readJSON() -> String {
        lock.lock()
        let copy = latestJSON
        lock.unlock()
        return copy
    }

    func start(port: UInt16 = 47291) {
        guard listener == nil, let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)

        do {
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            l.start(queue: queue)
            listener = l
        } catch {
            // Bỏ qua nếu cổng đã mở trước đó
        }
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 2048) { [weak self] _, _, _, _ in
            let body = self?.readJSON() ?? "{}"
            let response =
                "HTTP/1.1 200 OK\r\n" +
                "Content-Type: application/json\r\n" +
                "Content-Length: \(body.utf8.count)\r\n" +
                "Connection: close\r\n\r\n" +
                body
            conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                conn.cancel()
            })
        }
    }
}

// MARK: - Passthrough Overlay Window (Không chặn thao tác game)

@MainActor
final class PassthroughWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let hit = super.hitTest(point, with: event) else { return nil }
        if hit === self || hit === rootViewController?.view {
            return nil
        }
        return hit
    }
}

@MainActor
final class OverlayContainerVC: UIViewController {
    private let state = GlassBridgeState()
    private var hosting: UIHostingController<LiquidGlassPanelView>!
    private var panStartCenter: CGPoint = .zero

    private let expandedSize = CGSize(width: 248, height: 176)
    private let collapsedSize = CGSize(width: 136, height: 42)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        state.pushSnapshot()
        state.onToggleCollapse = { [weak self] collapsed in
            self?.animatePanelSize(collapsed: collapsed)
        }

        hosting = UIHostingController(rootView: LiquidGlassPanelView(state: state))
        hosting.view.backgroundColor = .clear
        hosting.view.clipsToBounds = false

        addChild(hosting)
        view.addSubview(hosting.view)
        hosting.didMove(toParent: self)

        hosting.view.frame = CGRect(x: 24, y: 74, width: expandedSize.width, height: expandedSize.height)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.cancelsTouchesInView = false
        hosting.view.addGestureRecognizer(pan)
    }

    private func animatePanelSize(collapsed: Bool) {
        let target = collapsed ? collapsedSize : expandedSize
        let origin = hosting.view.frame.origin
        UIView.animate(
            withDuration: 0.36,
            delay: 0,
            usingSpringWithDamping: 0.78,
            initialSpringVelocity: 0.4,
            options: [.allowUserInteraction]
        ) {
            self.hosting.view.frame = CGRect(origin: origin, size: target)
            self.clampIntoBounds()
        }
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let panel = gesture.view else { return }
        switch gesture.state {
        case .began:
            panStartCenter = panel.center
        case .changed:
            let t = gesture.translation(in: view)
            panel.center = CGPoint(x: panStartCenter.x + t.x, y: panStartCenter.y + t.y)
        case .ended, .cancelled:
            UIView.animate(withDuration: 0.25) {
                self.clampIntoBounds()
            }
        default:
            break
        }
    }

    private func clampIntoBounds() {
        let bounds = view.bounds.inset(by: view.safeAreaInsets)
        var frame = hosting.view.frame
        frame.origin.x = max(bounds.minX + 8, min(frame.origin.x, bounds.maxX - frame.width - 8))
        frame.origin.y = max(bounds.minY + 8, min(frame.origin.y, bounds.maxY - frame.height - 8))
        hosting.view.frame = frame
    }
}

@MainActor
final class OverlayManager {
    static let shared = OverlayManager()

    private var window: PassthroughWindow?
    private var observer: NSObjectProtocol?

    func installIfNeeded() {
        LocalHTTPBridge.shared.start(port: 47291)
        if attachWindow() { return }

        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                if self?.attachWindow() == true, let obs = self?.observer {
                    NotificationCenter.default.removeObserver(obs)
                    self?.observer = nil
                }
            }
        }
    }

    @discardableResult
    private func attachWindow() -> Bool {
        if window != nil { return true }
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive })
        else {
            return false
        }

        let w = PassthroughWindow(windowScene: scene)
        w.frame = scene.coordinateSpace.bounds
        w.windowLevel = .alert + 1
        w.backgroundColor = .clear
        w.rootViewController = OverlayContainerVC()
        w.isHidden = false
        window = w
        return true
    }
}

// MARK: - SwiftUI Native iOS 26 Liquid Glass UI

private struct LiquidGlassPanelView: View {
    @ObservedObject var state: GlassBridgeState

    var body: some View {
        let radius: CGFloat = state.isCollapsed ? 21 : 28
        panelContent
            .padding(state.isCollapsed ? 10 : 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(NativeLiquidGlassModifier(cornerRadius: radius))
            .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var panelContent: some View {
        if state.isCollapsed {
            HStack(spacing: 8) {
                Circle()
                    .fill(state.speedEnabled ? Color.white : Color.white.opacity(0.35))
                    .frame(width: 7, height: 7)
                Text("GLASS")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .tracking(1.2)
                    .foregroundStyle(.white)
                Spacer(minLength: 4)
                Button {
                    state.isCollapsed = false
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(.white.opacity(0.16), in: Circle())
                }
            }
        } else {
            VStack(spacing: 10) {
                HStack {
                    Text("LIQUID GLASS")
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .tracking(1.1)
                        .foregroundStyle(.white)
                    Spacer()
                    Button {
                        state.isCollapsed = true
                    } label: {
                        Image(systemName: "minus")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(.white.opacity(0.16), in: Circle())
                    }
                }

                Toggle(isOn: $state.speedEnabled) {
                    Text("Kích hoạt Boost")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                }
                .tint(.white)

                VStack(spacing: 3) {
                    HStack {
                        Text("Speed")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.72))
                        Spacer()
                        Text("\(Int(state.walkSpeed))")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                    }
                    Slider(value: $state.walkSpeed, in: 16...120, step: 1)
                        .tint(.white)
                }

                VStack(spacing: 3) {
                    HStack {
                        Text("Jump")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.72))
                        Spacer()
                        Text("\(Int(state.jumpPower))")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                    }
                    Slider(value: $state.jumpPower, in: 50...160, step: 1)
                        .tint(.white)
                }
            }
        }
    }
}

private struct NativeLiquidGlassModifier: ViewModifier {
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(.ultraThinMaterial, in: shape)
        }
    }
}
