import SwiftUI
import PDFKit
import WebKit

// MARK: - Preview blocks (Mac: packages/ui/src/components/markdown/MarkdownImageBlock.tsx, MarkdownPdfBlock.tsx)
// ```image-preview / ```pdf-preview / ```markdown-preview / ```html-preview fences hold JSON {"src"} or {"title","items":[{"src","label"}]}
// with paths on the SERVER's disk. Files come over the wire with file:readDataUrl (images, PDFs) and file:read (text),
// the same calls the Mac renderer's onReadFileDataUrl uses.

struct FileLoader {
    var readDataURL: (String) async -> Data?
    var readText: (String) async -> String?

    static let none = FileLoader(readDataURL: { _ in nil }, readText: { _ in nil })

    @MainActor static func make(_ store: WorkspaceStore) -> FileLoader {
        FileLoader(
            readDataURL: { path in
                if let d = PreviewCache.shared.get(path) { return d }
                guard let r = try? await store.connection?.invoke("file:readDataUrl", [.string(path)], timeout: 60),
                      let s = r.stringValue, let comma = s.firstIndex(of: ","),
                      let d = Data(base64Encoded: String(s[s.index(after: comma)...])) else { return nil }
                PreviewCache.shared.set(path, d)
                return d
            },
            readText: { path in
                (try? await store.connection?.invoke("file:read", [.string(path)], timeout: 30))?.stringValue
            })
    }
}

/// Small in-memory cache so scrolling back doesn't refetch.
final class PreviewCache: @unchecked Sendable {
    static let shared = PreviewCache()
    private let cache = NSCache<NSString, NSData>()
    init() { cache.totalCostLimit = 120 * 1024 * 1024 }
    func get(_ k: String) -> Data? { cache.object(forKey: k as NSString) as Data? }
    func set(_ k: String, _ d: Data) { cache.setObject(d as NSData, forKey: k as NSString, cost: d.count) }
}

private struct FileLoaderKey: EnvironmentKey { static let defaultValue = FileLoader.none }
extension EnvironmentValues {
    var fileLoader: FileLoader {
        get { self[FileLoaderKey.self] }
        set { self[FileLoaderKey.self] = newValue }
    }
}

struct PreviewSpec {
    struct Item: Hashable { var src: String; var label: String? }
    var title: String?
    var items: [Item]

    init?(_ json: String) {
        guard let j = JSONValue.parse(Data(json.utf8)) else { return nil }
        title = j["title"]?.stringValue
        if let arr = j["items"]?.arrayValue {
            items = arr.compactMap { i in i["src"]?.stringValue.map { Item(src: $0, label: i["label"]?.stringValue) } }
        } else if let s = j["src"]?.stringValue {
            items = [Item(src: s, label: nil)]
        } else { return nil }
        if items.isEmpty { return nil }
    }
}

struct PreviewBlock: View {
    enum Kind { case image, pdf, markdown, html }
    let kind: Kind
    let spec: PreviewSpec
    @State private var index = 0
    @State private var fullScreen = false
    @Environment(\.palette) private var p

    private var item: PreviewSpec.Item { spec.items[min(index, spec.items.count - 1)] }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().overlay(p.borderSubtle)
            content(item)
                .id(item.src)
                .contentShape(Rectangle())
                .onTapGesture { fullScreen = true }
        }
        .background(p.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(p.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .fullScreenCover(isPresented: $fullScreen) {
            PreviewFullScreen(kind: kind, spec: spec, index: $index).modifier(PaletteProvider())
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: kind == .image ? "photo" : kind == .pdf ? "doc.richtext" : kind == .html ? "globe" : "doc.text")
                .font(.system(size: ts(12))).foregroundStyle(p.textTertiary)
            if spec.items.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Array(spec.items.enumerated()), id: \.offset) { i, it in
                            Button { index = i } label: {
                                Text(it.label ?? (it.src as NSString).lastPathComponent)
                                    .font(.system(size: ts(12), weight: i == index ? .semibold : .regular))
                                    .foregroundStyle(i == index ? p.text : p.textSecondary)
                                    .padding(.horizontal, 9).padding(.vertical, 4)
                                    .background(i == index ? p.fillSelected : .clear, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else {
                Text(spec.title ?? item.label ?? (item.src as NSString).lastPathComponent)
                    .font(.system(size: ts(12.5), weight: .medium)).foregroundStyle(p.textSecondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button { fullScreen = true } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: ts(12)))
            }
            .buttonStyle(.plain).foregroundStyle(p.textTertiary)
        }
        .padding(.horizontal, 12).frame(height: 36)
    }

    @ViewBuilder private func content(_ it: PreviewSpec.Item) -> some View {
        switch kind {
        case .image: PreviewImage(path: it.src, maxHeight: 520)
        case .pdf: PreviewPDF(path: it.src).frame(height: 420)
        case .markdown: PreviewMarkdown(path: it.src, maxHeight: 360)
        // Static 400pt window onto the page (Mac: MarkdownHtmlBlock's 400px iframe). Touches go to the card so a
        // tap opens full screen, where it scrolls, zooms and follows links.
        case .html: PreviewHTML(path: it.src, interactive: false).frame(height: 400)
        }
    }
}

struct PreviewImage: View {
    let path: String
    var maxHeight: CGFloat? = nil
    @Environment(\.fileLoader) private var loader
    @Environment(\.palette) private var p
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: maxHeight)
            } else if failed {
                Label("Couldn't load \((path as NSString).lastPathComponent)", systemImage: "exclamationmark.triangle")
                    .font(Fonts.labelSm).foregroundStyle(p.textTertiary).padding(16)
            } else {
                ProgressView().frame(maxWidth: .infinity).frame(height: 160)
            }
        }
        .background(p.sunken)
        .task(id: path) {
            if let d = await loader.readDataURL(path), let img = UIImage(data: d) { image = img } else { failed = true }
        }
    }
}

struct PreviewPDF: UIViewRepresentable {
    let path: String
    @Environment(\.fileLoader) private var loader

    func makeUIView(context: Context) -> PDFView {
        let v = PDFView()
        v.autoScales = true
        v.displayMode = .singlePageContinuous
        Task { @MainActor in
            if let d = await loader.readDataURL(path) { v.document = PDFDocument(data: d) }
        }
        return v
    }
    func updateUIView(_ v: PDFView, context: Context) {}
}

struct PreviewMarkdown: View {
    let path: String
    var maxHeight: CGFloat? = nil
    @Environment(\.fileLoader) private var loader
    @Environment(\.palette) private var p
    @State private var text: String?

    var body: some View {
        Group {
            if let text {
                ScrollView { MarkdownView(text: text).padding(14) }.frame(maxHeight: maxHeight)
            } else {
                ProgressView().frame(maxWidth: .infinity).frame(height: 120)
            }
        }
        .task(id: path) { text = await loader.readText(path) ?? "Couldn't load this file." }
    }
}

struct PreviewFullScreen: View {
    let kind: PreviewBlock.Kind
    let spec: PreviewSpec
    @Binding var index: Int
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p

    var body: some View {
        NavigationStack {
            TabView(selection: $index) {
                ForEach(Array(spec.items.enumerated()), id: \.offset) { i, it in
                    page(it).tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: spec.items.count > 1 ? .always : .never))
            .background(kind == .image ? Color.black : kind == .html ? Color.white : p.paper)
            .navigationTitle(spec.items[min(index, spec.items.count - 1)].label ?? spec.title ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    @ViewBuilder private func page(_ it: PreviewSpec.Item) -> some View {
        switch kind {
        case .image:
            // Nov 14 2026: fit to the real window (UIScreen.main.bounds is wrong on the Duo and in a resized iPad
            // window, so screenshots/mockups came out tiny in the top-left). UIScrollView does pinch + pan + centring.
            ZoomableImagePage(path: it.src)
        case .pdf:
            PreviewPDF(path: it.src)
        case .markdown:
            PreviewMarkdown(path: it.src)
        case .html:
            PreviewHTML(path: it.src, interactive: true)
        }
    }
}


// MARK: - Full-screen zoomable image (fit to the view, pinch up to 6x, double-tap to zoom)

struct ZoomableImagePage: View {
    let path: String
    @Environment(\.fileLoader) private var loader
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            Color.black
            if let image {
                ZoomableImageView(image: image)
            } else if failed {
                Label("Couldn't load \((path as NSString).lastPathComponent)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.white.opacity(0.7))
            } else {
                ProgressView().tint(.white)
            }
        }
        .ignoresSafeArea(edges: .bottom)
        .task(id: path) {
            if let d = await loader.readDataURL(path), let img = UIImage(data: d) { image = img } else { failed = true }
        }
    }
}

struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> ZoomScrollView {
        let v = ZoomScrollView()
        v.setImage(image)
        return v
    }
    func updateUIView(_ v: ZoomScrollView, context: Context) {
        if v.imageView.image !== image { v.setImage(image) }
    }
}

final class ZoomScrollView: UIScrollView, UIScrollViewDelegate {
    let imageView = UIImageView()
    private var lastSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        backgroundColor = .black
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        bouncesZoom = true
        decelerationRate = .fast
        contentInsetAdjustmentBehavior = .never
        imageView.contentMode = .scaleAspectFit
        addSubview(imageView)
        let dt = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
        dt.numberOfTapsRequired = 2
        addGestureRecognizer(dt)
    }
    required init?(coder: NSCoder) { fatalError() }

    func setImage(_ img: UIImage) {
        imageView.image = img
        lastSize = .zero
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != lastSize, bounds.width > 0, bounds.height > 0, let img = imageView.image,
              img.size.width > 0, img.size.height > 0 else { centre(); return }
        lastSize = bounds.size
        // Lay the image out at its fitted size (zoom 1 = fills the window); zoom beyond that for detail.
        let fit = min(bounds.width / img.size.width, bounds.height / img.size.height)
        zoomScale = 1
        imageView.frame = CGRect(x: 0, y: 0, width: img.size.width * fit, height: img.size.height * fit)
        contentSize = imageView.frame.size
        minimumZoomScale = 1
        // Let small pixel-dense screenshots reach at least 1:1 pixels, and always allow some zoom.
        maximumZoomScale = max(4, min(8, 1 / fit * 1.5))
        centre()
    }

    private func centre() {
        let w = imageView.frame.width, h = imageView.frame.height
        contentInset = UIEdgeInsets(top: max(0, (bounds.height - h) / 2), left: max(0, (bounds.width - w) / 2),
                                    bottom: 0, right: 0)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { centre() }

    @objc private func doubleTap(_ g: UITapGestureRecognizer) {
        if zoomScale > minimumZoomScale + 0.01 {
            setZoomScale(minimumZoomScale, animated: true)
        } else {
            let p = g.location(in: imageView)
            let z = min(maximumZoomScale, 2.5)
            let w = bounds.width / z, h = bounds.height / z
            zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
        }
    }
}


// MARK: - HTML preview (Nov 21 2026; Mac: packages/ui MarkdownHtmlBlock.tsx + HTMLPreviewOverlay.tsx)
// The Mac shows the file in an iframe sandboxed WITHOUT allow-scripts, on white, links opening in the system
// browser. Same here: WKWebView with JavaScript off, a non-persistent data store, a content rule list that blocks
// every network load (data:/about: still resolve, so base64 fonts and images work), light appearance (the page is
// shown as authored, never recoloured for dark mode), and tapped links handed to Safari.

struct PreviewHTML: View {
    let path: String
    var interactive: Bool
    @Environment(\.fileLoader) private var loader
    @State private var html: String?
    @State private var failed = false

    var body: some View {
        ZStack {
            Color.white
            if let html {
                HTMLWebView(html: html, interactive: interactive)
            } else if failed {
                Label("Couldn't load \((path as NSString).lastPathComponent)", systemImage: "exclamationmark.triangle")
                    .font(Fonts.labelSm).foregroundStyle(.secondary).padding(16)
            } else {
                ProgressView()
            }
        }
        .environment(\.colorScheme, .light)
        .task(id: path) {
            let key = "html:" + path
            if let d = PreviewCache.shared.get(key), let s = String(data: d, encoding: .utf8) { html = s; return }
            var s = await loader.readText(path)
            if s == nil, let d = await loader.readDataURL(path) { s = String(data: d, encoding: .utf8) }
            if let s {
                PreviewCache.shared.set(key, Data(s.utf8))
                html = s
            } else { failed = true }
        }
    }
}

@MainActor enum HTMLSandbox {
    private static var rules: WKContentRuleList?
    private static let json = """
    [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^about:"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^blob:"},"action":{"type":"ignore-previous-rules"}}]
    """

    static func ruleList() async -> WKContentRuleList? {
        if let rules { return rules }
        let r = try? await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "agents-html-preview-offline-v1", encodedContentRuleList: json)
        rules = r
        return r
    }
}

struct HTMLWebView: UIViewRepresentable {
    let html: String
    var interactive: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = false
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = false
        cfg.dataDetectorTypes = []
        let v = WKWebView(frame: .zero, configuration: cfg)
        v.overrideUserInterfaceStyle = .light
        v.isOpaque = true
        v.backgroundColor = .white
        v.scrollView.backgroundColor = .white
        v.navigationDelegate = context.coordinator
        v.isUserInteractionEnabled = interactive
        v.scrollView.showsHorizontalScrollIndicator = interactive
        v.scrollView.showsVerticalScrollIndicator = interactive
        let page = html
        Task { @MainActor in
            // Load only once the blocker is installed, so nothing slips out before it applies.
            guard let rules = await HTMLSandbox.ruleList() else { return }
            cfg.userContentController.add(rules)
            context.coordinator.allowInitial = true
            v.loadHTMLString(page, baseURL: URL(string: "about:blank"))
        }
        return v
    }

    func updateUIView(_ v: WKWebView, context: Context) { v.isUserInteractionEnabled = interactive }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var allowInitial = false

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            let url = action.request.url
            // In-page anchors (#section) and the initial about:blank load stay inside.
            if let url, url.scheme == "about" || url.scheme == "data" {
                decisionHandler(allowInitial || action.navigationType == .other ? .allow : .cancel); return
            }
            if action.navigationType == .linkActivated, let url,
               ["http", "https", "mailto", "tel"].contains(url.scheme?.lowercased() ?? "") {
                UIApplication.shared.open(url)
            }
            decisionHandler(.cancel)
        }
    }
}
