import Combine
import UIKit

@MainActor
final class CaptureDetailViewController: UIViewController {
    private let capture: Capture
    private let store: CaptureStore

    private let scrollView = UIScrollView()
    private let contentStack = UIStackView()
    private let segmentedControl = UISegmentedControl(items: ["概览", "请求", "响应"])

    private let overviewContainer = UIStackView()
    private let requestContainer = UIStackView()
    private let responseContainer = UIStackView()

    private var favoriteActionRowButton: UIButton?
    private var favoriteBarItem: UIBarButtonItem?
    private var moreBarItem: UIBarButtonItem?
    private var lastRenderedIsFavorite: Bool?
    private var isExportingHAR = false
    private lazy var toast = ToastPresenter(hostView: view)
    private var cancellables: Set<AnyCancellable> = []

    init(capture: Capture, store: CaptureStore) {
        self.capture = capture
        self.store = store
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = capture.host
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemGroupedBackground

        setupToolbar()
        setupLayout()
        buildSummaryCard()
        buildOverviewSection()
        buildRequestSection()
        buildResponseSection()

        segmentedControl.selectedSegmentIndex = 2
        updateSelectedTab()

        store.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshFavoriteUI()
            }
            .store(in: &cancellables)
    }

    private func setupToolbar() {
        let favItem = UIBarButtonItem(
            image: UIImage(systemName: "star"),
            style: .plain,
            target: self,
            action: #selector(toggleFavorite)
        )
        let shareItem = UIBarButtonItem(
            image: UIImage(systemName: "square.and.arrow.up"),
            style: .plain,
            target: self,
            action: #selector(shareCapture)
        )
        let moreItem = UIBarButtonItem(
            image: UIImage(systemName: "ellipsis.circle"),
            menu: nil
        )
        favoriteBarItem = favItem
        moreBarItem = moreItem
        navigationItem.rightBarButtonItems = [moreItem, shareItem, favItem]
        refreshFavoriteUI()
    }

    private func refreshFavoriteUI() {
        let isFav = store.isFavorite(capture)
        guard lastRenderedIsFavorite != isFav else { return }
        lastRenderedIsFavorite = isFav
        favoriteBarItem?.image = UIImage(systemName: isFav ? "star.fill" : "star")
        favoriteBarItem?.tintColor = isFav ? .systemOrange : nil
        favoriteBarItem?.accessibilityLabel = isFav ? "取消收藏" : "加入收藏"
        moreBarItem?.menu = makeMoreMenu()
        favoriteActionRowButton?.setTitle(isFav ? "取消收藏" : "加入收藏", for: .normal)
    }

    private func makeMoreMenu() -> UIMenu {
        let isFav = store.isFavorite(capture)
        let favAction = UIAction(
            title: isFav ? "取消收藏" : "加入收藏",
            image: UIImage(systemName: isFav ? "star.slash" : "star")
        ) { [weak self] _ in
            self?.toggleFavorite()
        }

        var copyActions: [UIAction] = [
            UIAction(title: "复制 URL") { [weak self] _ in
                guard let self else { return }
                self.toast.copy(self.capture.fullURL, label: "已复制 URL")
            },
            UIAction(title: "复制为 cURL") { [weak self] _ in
                guard let self else { return }
                self.toast.copy(self.capture.cURLCommand, label: "已复制 cURL")
            },
        ]
        let respBody = capture.displayRespBody
        if !respBody.isEmpty {
            copyActions.append(UIAction(title: "复制响应体") { [weak self] _ in
                self?.toast.copy(respBody, label: "已复制响应体")
            })
        }
        let reqBody = capture.displayReqBody
        if !reqBody.isEmpty {
            copyActions.append(UIAction(title: "复制请求体") { [weak self] _ in
                self?.toast.copy(reqBody, label: "已复制请求体")
            })
        }

        let reportAction = UIAction(title: "复制完整报告") { [weak self] _ in
            guard let self else { return }
            self.toast.copy(self.capture.detailText, label: "已复制完整报告")
        }

        var exportActions: [UIAction] = [reportAction]
        if !capture.isTunnelOrNonHTTP {
            let exportHARAction = UIAction(
                title: "导出为 HAR",
                image: UIImage(systemName: "square.and.arrow.up")
            ) { [weak self] _ in
                guard let self else { return }
                self.exportSingleCaptureAsHAR(barButtonItem: self.moreBarItem)
            }
            exportActions.append(exportHARAction)
        }

        return UIMenu(children: [
            UIMenu(options: .displayInline, children: [favAction]),
            UIMenu(options: .displayInline, children: copyActions),
            UIMenu(options: .displayInline, children: exportActions),
        ])
    }

    @objc private func toggleFavorite() {
        let added = store.toggleFavorite(capture)
        refreshFavoriteUI()
        toast.show(added ? "已加入收藏" : "已取消收藏")
    }

    @objc private func shareCapture(_ sender: UIBarButtonItem) {
        let activity = UIActivityViewController(activityItems: [capture.detailText], applicationActivities: nil)
        activity.popoverPresentationController?.barButtonItem = sender
        present(activity, animated: true)
    }

    private func makeSingleCaptureFileStem() -> String {
        let safeHost = capture.host
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "/", with: "_")
        let base = safeHost.isEmpty ? "capture" : safeHost
        return "mitmcat-\(base)-\(capture.id)"
    }

    private func exportSingleCaptureAsHAR(barButtonItem: UIBarButtonItem? = nil, sourceView: UIView? = nil) {
        guard !isExportingHAR else { return }
        isExportingHAR = true
        Haptics.selection()

        let captureToExport = capture
        let fileStem = makeSingleCaptureFileStem()
        let options = HARExportOptions(excludedCategories: [], includeBodies: true)

        Task { @MainActor [weak self] in
            defer { self?.isExportingHAR = false }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try HARExporter.exportToTemporaryFile(
                        captures: [captureToExport],
                        options: options,
                        fileStem: fileStem
                    )
                }.value

                guard let self else {
                    HARExporter.cleanupTemporaryFile(result.fileURL)
                    return
                }

                let fileURL = result.fileURL
                let activity = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
                activity.completionWithItemsHandler = { type, completed, _, error in
                    guard completed || type == nil || error != nil else { return }
                    HARExporter.cleanupTemporaryFile(fileURL)
                }
                if let popover = activity.popoverPresentationController {
                    if let barButtonItem {
                        popover.barButtonItem = barButtonItem
                    } else if let anchor = sourceView ?? self.view {
                        popover.sourceView = anchor
                        popover.sourceRect = sourceView != nil
                            ? anchor.bounds
                            : CGRect(x: anchor.bounds.midX, y: anchor.bounds.midY, width: 1, height: 1)
                    }
                }
                self.present(activity, animated: true)
            } catch {
                self?.toast.show(error.localizedDescription)
            }
        }
    }

    private func setupLayout() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.alwaysBounceVertical = true
        view.addSubview(scrollView)

        contentStack.axis = .vertical
        contentStack.spacing = 14
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentStack)

        segmentedControl.addTarget(self, action: #selector(segmentChanged), for: .valueChanged)

        for container in [overviewContainer, requestContainer, responseContainer] {
            container.axis = .vertical
            container.spacing = 14
        }

        let contentLeading = contentStack.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor, constant: 16)
        contentLeading.priority = UILayoutPriority(999)
        let contentTrailing = contentStack.trailingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.trailingAnchor, constant: -16)
        contentTrailing.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 10),
            contentStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -28),
            contentLeading,
            contentTrailing,
            // iPad 横屏：内容列最宽 760pt 居中
            contentStack.centerXAnchor.constraint(equalTo: scrollView.frameLayoutGuide.centerXAnchor),
            contentStack.widthAnchor.constraint(lessThanOrEqualToConstant: 760),
        ])
    }

    @objc private func segmentChanged() {
        updateSelectedTab()
    }

    private func updateSelectedTab() {
        overviewContainer.isHidden = segmentedControl.selectedSegmentIndex != 0
        requestContainer.isHidden = segmentedControl.selectedSegmentIndex != 1
        responseContainer.isHidden = segmentedControl.selectedSegmentIndex != 2
    }

    // MARK: - Summary Card

    private func buildSummaryCard() {
        let card = makeCardContainer()
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
        ])

        let methodBadge = BadgeLabel()
        methodBadge.configureMethod(capture.method)
        let statusBadge = BadgeLabel()
        statusBadge.configureStatus(capture.status, hasError: capture.hasError)

        let schemeLabel = UILabel()
        schemeLabel.text = capture.scheme.uppercased()
        schemeLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        schemeLabel.textColor = capture.isHTTPS ? .secondaryLabel : .systemOrange

        let timeLabel = UILabel()
        timeLabel.text = capture.compactDateTime
        timeLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        timeLabel.textColor = .secondaryLabel
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)

        let topRow = UIStackView(arrangedSubviews: [methodBadge, statusBadge, schemeLabel, UIView(), timeLabel])
        topRow.axis = .horizontal
        topRow.alignment = .center
        topRow.spacing = 8
        stack.addArrangedSubview(topRow)

        let urlButton = UIButton(type: .system)
        urlButton.backgroundColor = .tertiarySystemGroupedBackground
        urlButton.layer.cornerRadius = 8
        urlButton.layer.cornerCurve = .continuous
        urlButton.contentHorizontalAlignment = .leading
        var urlConfig = UIButton.Configuration.plain()
        urlConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10)
        urlConfig.attributedTitle = AttributedString(NSAttributedString(
            string: capture.fullURL,
            attributes: [
                .font: UIFont.monospacedSystemFont(ofSize: 12.5, weight: .regular),
                .foregroundColor: UIColor.label,
            ]
        ))
        urlButton.configuration = urlConfig
        urlButton.titleLabel?.numberOfLines = 0
        urlButton.titleLabel?.lineBreakMode = .byCharWrapping
        urlButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.toast.copy(self.capture.fullURL, label: "已复制 URL")
        }, for: .touchUpInside)
        stack.addArrangedSubview(urlButton)

        let metricsRow = UIStackView(arrangedSubviews: [
            makeMetricCell(label: "耗时", value: capture.formattedDuration),
            makeMetricCell(label: "请求", value: capture.formattedReqSize),
            makeMetricCell(label: "响应", value: capture.formattedRespSize),
        ])
        metricsRow.axis = .horizontal
        metricsRow.distribution = .fillEqually
        metricsRow.spacing = 8
        stack.addArrangedSubview(metricsRow)

        if let error = capture.error, !error.isEmpty {
            let errorBox = UIView()
            errorBox.backgroundColor = UIColor.systemRed.withAlphaComponent(0.08)
            errorBox.layer.cornerRadius = 8
            errorBox.layer.cornerCurve = .continuous

            let errLabel = UILabel()
            errLabel.text = error
            errLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            errLabel.textColor = .systemRed
            errLabel.numberOfLines = 0
            errLabel.translatesAutoresizingMaskIntoConstraints = false
            errorBox.addSubview(errLabel)
            NSLayoutConstraint.activate([
                errLabel.topAnchor.constraint(equalTo: errorBox.topAnchor, constant: 10),
                errLabel.bottomAnchor.constraint(equalTo: errorBox.bottomAnchor, constant: -10),
                errLabel.leadingAnchor.constraint(equalTo: errorBox.leadingAnchor, constant: 10),
                errLabel.trailingAnchor.constraint(equalTo: errorBox.trailingAnchor, constant: -10),
            ])
            stack.addArrangedSubview(errorBox)
        }

        contentStack.addArrangedSubview(card)
        contentStack.addArrangedSubview(segmentedControl)
        contentStack.addArrangedSubview(overviewContainer)
        contentStack.addArrangedSubview(requestContainer)
        contentStack.addArrangedSubview(responseContainer)
    }

    private func makeMetricCell(label: String, value: String) -> UIView {
        let box = UIView()
        box.backgroundColor = .tertiarySystemGroupedBackground
        box.layer.cornerRadius = 8
        box.layer.cornerCurve = .continuous

        let title = UILabel()
        title.text = label
        title.font = .preferredFont(forTextStyle: .caption2)
        title.textColor = .secondaryLabel

        let val = UILabel()
        val.text = value
        val.font = .monospacedSystemFont(ofSize: 13, weight: .semibold)
        val.textColor = .label
        val.numberOfLines = 1

        let stack = UIStackView(arrangedSubviews: [title, val])
        stack.axis = .vertical
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
        ])
        return box
    }

    // MARK: - Overview Section

    private func buildOverviewSection() {
        var rows: [(String, String)] = [
            ("方法", capture.method),
            ("状态", capture.statusLabel),
            ("协议", capture.scheme.uppercased()),
            ("HTTP 版本", capture.resolvedHTTPVersion),
            ("主机", capture.host),
            ("路径", capture.path.isEmpty ? "/" : capture.path),
            ("时间", capture.detailedTime),
            ("耗时", capture.formattedDuration),
            ("请求大小", "\(capture.formattedReqSize) (\(capture.reqSize) B)"),
            ("响应大小", "\(capture.formattedRespSize) (\(capture.respSize) B)"),
        ]
        if let decodedSize = capture.respDecodedSize, decodedSize != capture.respSize {
            rows.append(("解压后大小", "\(Capture.formatBytes(decodedSize)) (\(decodedSize) B)"))
        }
        if let ct = capture.responseContentType {
            rows.append(("Content-Type", ct))
        }

        let generalStack = UIStackView()
        generalStack.axis = .vertical
        for (index, item) in rows.enumerated() {
            generalStack.addArrangedSubview(makeKeyValueRow(key: item.0, value: item.1))
            if index < rows.count - 1 {
                generalStack.addArrangedSubview(makeInsetDivider())
            }
        }
        overviewContainer.addArrangedSubview(makeTitledCard(title: "基本信息", content: generalStack))

        let actionsStack = UIStackView()
        actionsStack.axis = .vertical
        let favBtn = makeActionRow(title: store.isFavorite(capture) ? "取消收藏" : "加入收藏") { [weak self] _ in
            self?.toggleFavorite()
        }
        favoriteActionRowButton = favBtn
        actionsStack.addArrangedSubview(favBtn)
        actionsStack.addArrangedSubview(makeInsetDivider())
        actionsStack.addArrangedSubview(makeActionRow(title: "复制 URL") { [weak self] _ in
            guard let self else { return }
            self.toast.copy(self.capture.fullURL, label: "已复制 URL")
        })
        actionsStack.addArrangedSubview(makeInsetDivider())
        actionsStack.addArrangedSubview(makeActionRow(title: "复制为 cURL") { [weak self] _ in
            guard let self else { return }
            self.toast.copy(self.capture.cURLCommand, label: "已复制 cURL")
        })
        actionsStack.addArrangedSubview(makeInsetDivider())
        actionsStack.addArrangedSubview(makeActionRow(title: "复制完整报告") { [weak self] _ in
            guard let self else { return }
            self.toast.copy(self.capture.detailText, label: "已复制完整报告")
        })
        if !capture.isTunnelOrNonHTTP {
            actionsStack.addArrangedSubview(makeInsetDivider())
            actionsStack.addArrangedSubview(makeActionRow(title: "导出为 HAR") { [weak self] button in
                self?.exportSingleCaptureAsHAR(sourceView: button)
            })
        }
        overviewContainer.addArrangedSubview(makeTitledCard(title: "操作", content: actionsStack))
    }

    private func makeKeyValueRow(key: String, value: String) -> UIView {
        let button = UIButton(type: .system)
        button.addAction(UIAction { [weak self] _ in
            self?.toast.copy(value, label: "已复制 \(key)")
        }, for: .touchUpInside)

        let keyLabel = UILabel()
        keyLabel.text = key
        keyLabel.font = .preferredFont(forTextStyle: .subheadline)
        keyLabel.textColor = .secondaryLabel
        keyLabel.setContentHuggingPriority(.required, for: .horizontal)
        keyLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let valueLabel = UILabel()
        valueLabel.text = value
        valueLabel.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        valueLabel.textColor = .label
        valueLabel.textAlignment = .right
        valueLabel.numberOfLines = 0

        let stack = UIStackView(arrangedSubviews: [keyLabel, valueLabel])
        stack.axis = .horizontal
        stack.alignment = .top
        stack.spacing = 12
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false

        button.addSubview(stack)
        NSLayoutConstraint.activate([
            keyLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 96),
            stack.topAnchor.constraint(equalTo: button.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: button.bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -14),
        ])
        return button
    }

    private func makeActionRow(title: String, handler: @escaping (UIButton) -> Void) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = .preferredFont(forTextStyle: .subheadline)
        button.contentHorizontalAlignment = .leading
        var config = UIButton.Configuration.plain()
        config.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 14, bottom: 12, trailing: 14)
        button.configuration = config
        button.addAction(UIAction { [weak button] _ in
            guard let button else { return }
            handler(button)
        }, for: .touchUpInside)
        return button
    }

    // MARK: - Request & Response Sections

    private func buildRequestSection() {
        let headersCard = HeadersCardView(
            title: "请求头",
            headers: capture.sortedReqHeaders,
            onCopy: { [weak self] text, label in self?.toast.copy(text, label: label) }
        )
        let bodyCard = BodyPreviewCardView(
            title: "请求体",
            rawBody: capture.displayReqBody,
            byteCount: capture.reqSize,
            decodedByteCount: nil,
            bodyState: capture.parsedReqBodyState,
            onCopy: { [weak self] text, label in self?.toast.copy(text, label: label) }
        )
        requestContainer.addArrangedSubview(headersCard)
        requestContainer.addArrangedSubview(bodyCard)
    }

    private func buildResponseSection() {
        let bodyCard = BodyPreviewCardView(
            title: "响应体",
            rawBody: capture.displayRespBody,
            byteCount: capture.respSize,
            decodedByteCount: capture.respDecodedSize,
            bodyState: capture.parsedRespBodyState,
            onCopy: { [weak self] text, label in self?.toast.copy(text, label: label) }
        )
        let headersCard = HeadersCardView(
            title: "响应头",
            headers: capture.sortedRespHeaders,
            onCopy: { [weak self] text, label in self?.toast.copy(text, label: label) }
        )
        responseContainer.addArrangedSubview(bodyCard)
        responseContainer.addArrangedSubview(headersCard)
    }

    // MARK: - Card Helpers

    private func makeCardContainer() -> UIView {
        let view = UIView()
        view.backgroundColor = .secondarySystemGroupedBackground
        view.layer.cornerRadius = 14
        view.layer.cornerCurve = .continuous
        view.clipsToBounds = true
        return view
    }

    private func makeTitledCard(title: String, content: UIView) -> UIView {
        let card = makeCardContainer()
        let headerLabel = UILabel()
        headerLabel.text = title
        headerLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        headerLabel.textColor = .secondaryLabel
        headerLabel.translatesAutoresizingMaskIntoConstraints = false

        let headerWrap = UIView()
        headerWrap.addSubview(headerLabel)
        NSLayoutConstraint.activate([
            headerLabel.topAnchor.constraint(equalTo: headerWrap.topAnchor, constant: 10),
            headerLabel.bottomAnchor.constraint(equalTo: headerWrap.bottomAnchor, constant: -10),
            headerLabel.leadingAnchor.constraint(equalTo: headerWrap.leadingAnchor, constant: 14),
            headerLabel.trailingAnchor.constraint(equalTo: headerWrap.trailingAnchor, constant: -14),
        ])

        let stack = UIStackView(arrangedSubviews: [headerWrap, makeFullDivider(), content])
        stack.axis = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
        ])
        return card
    }

    private func makeFullDivider() -> UIView {
        let line = UIView()
        line.backgroundColor = .separator
        line.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale).isActive = true
        return line
    }

    private func makeInsetDivider() -> UIView {
        let wrap = UIView()
        let line = UIView()
        line.backgroundColor = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(line)
        NSLayoutConstraint.activate([
            line.topAnchor.constraint(equalTo: wrap.topAnchor),
            line.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
            line.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 14),
            line.trailingAnchor.constraint(equalTo: wrap.trailingAnchor),
            line.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale),
        ])
        return wrap
    }
}

// MARK: - Collapsible Headers Card

private final class HeadersCardView: UIView {
    private let headers: [(key: String, value: String)]
    private let onCopy: (String, String) -> Void
    private var isExpanded = true

    private let chevronView = UIImageView()
    private let divider = UIView()
    private let bodyStack = UIStackView()

    init(title: String, headers: [(key: String, value: String)], onCopy: @escaping (String, String) -> Void) {
        self.headers = headers
        self.onCopy = onCopy
        super.init(frame: .zero)

        backgroundColor = .secondarySystemGroupedBackground
        layer.cornerRadius = 14
        layer.cornerCurve = .continuous
        clipsToBounds = true

        let chevronConfig = UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        chevronView.image = UIImage(systemName: "chevron.down", withConfiguration: chevronConfig)
        chevronView.tintColor = .secondaryLabel
        chevronView.contentMode = .scaleAspectFit
        chevronView.widthAnchor.constraint(equalToConstant: 12).isActive = true

        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .secondaryLabel

        let countLabel = UILabel()
        countLabel.text = "\(headers.count)"
        countLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        countLabel.textColor = .secondaryLabel

        let toggleButton = UIButton(type: .system)
        let toggleStack = UIStackView(arrangedSubviews: [chevronView, titleLabel, countLabel])
        toggleStack.axis = .horizontal
        toggleStack.alignment = .center
        toggleStack.spacing = 6
        toggleStack.isUserInteractionEnabled = false
        toggleStack.translatesAutoresizingMaskIntoConstraints = false
        toggleButton.addSubview(toggleStack)
        NSLayoutConstraint.activate([
            toggleStack.topAnchor.constraint(equalTo: toggleButton.topAnchor),
            toggleStack.bottomAnchor.constraint(equalTo: toggleButton.bottomAnchor),
            toggleStack.leadingAnchor.constraint(equalTo: toggleButton.leadingAnchor),
            toggleStack.trailingAnchor.constraint(equalTo: toggleButton.trailingAnchor),
        ])
        toggleButton.addAction(UIAction { [weak self] _ in
            self?.toggleExpanded()
        }, for: .touchUpInside)

        let headerBar = UIStackView(arrangedSubviews: [toggleButton, UIView()])
        headerBar.axis = .horizontal
        headerBar.alignment = .center
        headerBar.spacing = 8
        headerBar.isLayoutMarginsRelativeArrangement = true
        headerBar.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14)

        if !headers.isEmpty {
            let copyBtn = UIButton(type: .system)
            copyBtn.setTitle("复制", for: .normal)
            copyBtn.titleLabel?.font = .systemFont(ofSize: 12.5, weight: .medium)
            copyBtn.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                let all = self.headers.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
                self.onCopy(all, "已复制标头")
            }, for: .touchUpInside)
            headerBar.addArrangedSubview(copyBtn)
        }

        divider.backgroundColor = .separator
        divider.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale).isActive = true

        bodyStack.axis = .vertical
        if headers.isEmpty {
            let empty = UILabel()
            empty.text = "没有捕获到标头"
            empty.font = .preferredFont(forTextStyle: .subheadline)
            empty.textColor = .tertiaryLabel
            empty.textAlignment = .center
            empty.translatesAutoresizingMaskIntoConstraints = false
            let wrap = UIView()
            wrap.addSubview(empty)
            NSLayoutConstraint.activate([
                empty.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 18),
                empty.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -18),
                empty.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 14),
                empty.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -14),
            ])
            bodyStack.addArrangedSubview(wrap)
        } else {
            for (index, item) in headers.enumerated() {
                bodyStack.addArrangedSubview(makeHeaderRow(key: item.key, value: item.value))
                if index < headers.count - 1 {
                    let wrap = UIView()
                    let sep = UIView()
                    sep.backgroundColor = .separator
                    sep.translatesAutoresizingMaskIntoConstraints = false
                    wrap.addSubview(sep)
                    NSLayoutConstraint.activate([
                        sep.topAnchor.constraint(equalTo: wrap.topAnchor),
                        sep.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
                        sep.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 14),
                        sep.trailingAnchor.constraint(equalTo: wrap.trailingAnchor),
                        sep.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale),
                    ])
                    bodyStack.addArrangedSubview(wrap)
                }
            }
        }

        let root = UIStackView(arrangedSubviews: [headerBar, divider, bodyStack])
        root.axis = .vertical
        root.translatesAutoresizingMaskIntoConstraints = false
        addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: topAnchor),
            root.bottomAnchor.constraint(equalTo: bottomAnchor),
            root.leadingAnchor.constraint(equalTo: leadingAnchor),
            root.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func makeHeaderRow(key: String, value: String) -> UIView {
        let button = UIButton(type: .system)
        button.addAction(UIAction { [weak self] _ in
            self?.onCopy("\(key): \(value)", "已复制 \(key)")
        }, for: .touchUpInside)

        let kLabel = UILabel()
        kLabel.text = key
        kLabel.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        kLabel.textColor = CapturePalette.adaptiveIndigo
        kLabel.numberOfLines = 0

        let vLabel = UILabel()
        vLabel.text = value
        vLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        vLabel.textColor = .label
        vLabel.numberOfLines = 0

        let stack = UIStackView(arrangedSubviews: [kLabel, vLabel])
        stack.axis = .vertical
        stack.spacing = 2
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: button.topAnchor, constant: 9),
            stack.bottomAnchor.constraint(equalTo: button.bottomAnchor, constant: -9),
            stack.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -14),
        ])
        return button
    }

    private func toggleExpanded() {
        isExpanded.toggle()
        let config = UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        chevronView.image = UIImage(systemName: isExpanded ? "chevron.down" : "chevron.right", withConfiguration: config)
        UIView.animate(withDuration: 0.2) {
            self.divider.isHidden = !self.isExpanded
            self.bodyStack.isHidden = !self.isExpanded
            self.superview?.layoutIfNeeded()
        }
    }
}

// MARK: - Body Preview Card

private final class BodyPreviewCardView: UIView {
    private static let maxDisplayBytes = 64 * 1024

    private let rawBody: String
    private let rawUTF8Count: Int
    private let isPreviewTruncated: Bool
    private let previewRawText: String
    private let prettyJSONPreviewText: String?
    private let fullPrettyJSONText: String?
    private let isPrettyPreviewTruncated: Bool
    private let onCopy: (String, String) -> Void

    private var prettyMode = true
    private var wrapLines = true

    private var prettyButton: UIButton?
    private var wrapButton: UIButton?
    private var largeBodyBanner: UIView?
    private let wrappedTextView = UITextView()
    private let horizontalScroll = UIScrollView()
    private let unwrappedTextView = UITextView()

    private var displayedText: String {
        if prettyMode, let pretty = prettyJSONPreviewText {
            return pretty
        }
        return previewRawText
    }

    init(
        title: String,
        rawBody: String,
        byteCount: Int64,
        decodedByteCount: Int64? = nil,
        bodyState: CaptureBodyState = .complete,
        onCopy: @escaping (String, String) -> Void
    ) {
        self.rawBody = rawBody
        let utf8Count = rawBody.utf8.count
        self.rawUTF8Count = utf8Count
        let truncatedRaw = utf8Count > Self.maxDisplayBytes
        self.isPreviewTruncated = truncatedRaw
        self.previewRawText = truncatedRaw ? Self.utf8Prefix(rawBody, maxBytes: Self.maxDisplayBytes) : rawBody

        if truncatedRaw {
            self.fullPrettyJSONText = nil
            self.prettyJSONPreviewText = nil
            self.isPrettyPreviewTruncated = false
        } else if let pretty = Capture.prettyJSON(from: rawBody, maxInputBytes: Self.maxDisplayBytes) {
            self.fullPrettyJSONText = pretty
            if pretty.utf8.count > Self.maxDisplayBytes {
                self.prettyJSONPreviewText = Self.utf8Prefix(pretty, maxBytes: Self.maxDisplayBytes)
                self.isPrettyPreviewTruncated = true
            } else {
                self.prettyJSONPreviewText = pretty
                self.isPrettyPreviewTruncated = false
            }
        } else {
            self.fullPrettyJSONText = nil
            self.prettyJSONPreviewText = nil
            self.isPrettyPreviewTruncated = false
        }

        self.onCopy = onCopy
        super.init(frame: .zero)

        backgroundColor = .secondarySystemGroupedBackground
        layer.cornerRadius = 14
        layer.cornerCurve = .continuous
        clipsToBounds = true

        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .secondaryLabel
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let sizeLabel = UILabel()
        if let decoded = decodedByteCount, decoded > 0, decoded != byteCount {
            sizeLabel.text = "\(Capture.formatBytes(byteCount))→\(Capture.formatBytes(decoded))"
        } else {
            sizeLabel.text = Capture.formatBytes(byteCount)
        }
        sizeLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        sizeLabel.textColor = .secondaryLabel
        sizeLabel.lineBreakMode = .byTruncatingTail
        sizeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let leftStack = UIStackView(arrangedSubviews: [titleLabel, sizeLabel])
        leftStack.axis = .horizontal
        leftStack.alignment = .center
        leftStack.spacing = 6

        let headerBar = UIStackView(arrangedSubviews: [leftStack, UIView()])
        headerBar.axis = .horizontal
        headerBar.alignment = .center
        headerBar.spacing = 8
        headerBar.isLayoutMarginsRelativeArrangement = true
        headerBar.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14)

        if let tag = bodyState.localizedTag {
            let stateBadge = BadgeLabel()
            stateBadge.text = tag
            stateBadge.font = .systemFont(ofSize: 10.5, weight: .semibold)
            stateBadge.textColor = .systemOrange
            stateBadge.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.14)
            stateBadge.contentInsets = UIEdgeInsets(top: 2, left: 6, bottom: 2, right: 6)
            stateBadge.layer.cornerRadius = 5
            headerBar.addArrangedSubview(stateBadge)
        }

        if !rawBody.isEmpty {
            if prettyJSONPreviewText != nil {
                let btn = UIButton(type: .system)
                btn.titleLabel?.font = .systemFont(ofSize: 12.5, weight: .medium)
                btn.setContentHuggingPriority(.required, for: .horizontal)
                btn.setContentCompressionResistancePriority(.required, for: .horizontal)
                btn.addAction(UIAction { [weak self] _ in
                    guard let self else { return }
                    self.prettyMode.toggle()
                    Haptics.selection()
                    self.refreshCodeDisplay()
                }, for: .touchUpInside)
                prettyButton = btn
                headerBar.addArrangedSubview(btn)
            }

            let wrapBtn = UIButton(type: .system)
            wrapBtn.titleLabel?.font = .systemFont(ofSize: 12.5, weight: .medium)
            wrapBtn.setContentHuggingPriority(.required, for: .horizontal)
            wrapBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
            wrapBtn.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                self.wrapLines.toggle()
                Haptics.selection()
                self.refreshCodeDisplay()
            }, for: .touchUpInside)
            wrapButton = wrapBtn
            headerBar.addArrangedSubview(wrapBtn)

            let copyBtn = UIButton(type: .system)
            copyBtn.setTitle("复制", for: .normal)
            copyBtn.titleLabel?.font = .systemFont(ofSize: 12.5, weight: .medium)
            copyBtn.setContentHuggingPriority(.required, for: .horizontal)
            copyBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
            copyBtn.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                let copyText: String
                if self.isPreviewTruncated {
                    copyText = self.rawBody
                } else if self.prettyMode, let fullPretty = self.fullPrettyJSONText {
                    copyText = fullPretty
                } else {
                    copyText = self.rawBody
                }
                self.onCopy(copyText, "已复制正文")
            }, for: .touchUpInside)
            headerBar.addArrangedSubview(copyBtn)
        }

        let divider = UIView()
        divider.backgroundColor = .separator
        divider.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale).isActive = true

        let contentStack = UIStackView()
        contentStack.axis = .vertical
        contentStack.spacing = 8

        if rawBody.isEmpty {
            let empty = UILabel()
            if bodyState == .evicted {
                empty.text = "正文已因内存预算回收，请求/响应头已完整保留"
            } else if bodyState == .decompressFailed {
                empty.text = "正文解压失败，无法预览文本内容"
            } else {
                empty.text = byteCount > 0 ? "未捕获到正文" : "正文为空"
            }
            empty.font = .preferredFont(forTextStyle: .subheadline)
            empty.textColor = .tertiaryLabel
            empty.textAlignment = .center
            empty.numberOfLines = 0
            empty.translatesAutoresizingMaskIntoConstraints = false
            let wrap = UIView()
            wrap.addSubview(empty)
            NSLayoutConstraint.activate([
                empty.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 22),
                empty.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -22),
                empty.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 14),
                empty.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -14),
            ])
            contentStack.addArrangedSubview(wrap)
        } else {
            contentStack.isLayoutMarginsRelativeArrangement = true
            contentStack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)

            if isPreviewTruncated || isPrettyPreviewTruncated {
                let bannerBytes = Int64(max(rawUTF8Count, fullPrettyJSONText?.utf8.count ?? 0))
                let banner = makeLargeBodyBanner(totalBytes: bannerBytes)
                largeBodyBanner = banner
                contentStack.addArrangedSubview(banner)
            }

            if Capture.isBinaryPreview(rawBody) {
                let binLabel = UILabel()
                binLabel.text = "二进制内容（Base64 预览）"
                binLabel.font = .preferredFont(forTextStyle: .caption1)
                binLabel.textColor = .secondaryLabel
                contentStack.addArrangedSubview(binLabel)
            }

            configureCodeTextView(wrappedTextView)
            wrappedTextView.backgroundColor = .tertiarySystemGroupedBackground
            wrappedTextView.layer.cornerRadius = 8
            wrappedTextView.layer.cornerCurve = .continuous
            wrappedTextView.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)

            horizontalScroll.backgroundColor = .tertiarySystemGroupedBackground
            horizontalScroll.layer.cornerRadius = 8
            horizontalScroll.layer.cornerCurve = .continuous
            horizontalScroll.showsHorizontalScrollIndicator = true
            horizontalScroll.showsVerticalScrollIndicator = false

            configureCodeTextView(unwrappedTextView)
            unwrappedTextView.backgroundColor = .clear
            unwrappedTextView.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
            unwrappedTextView.textContainer.lineBreakMode = .byClipping
            unwrappedTextView.textContainer.widthTracksTextView = false
            unwrappedTextView.textContainer.size = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            unwrappedTextView.translatesAutoresizingMaskIntoConstraints = false
            horizontalScroll.addSubview(unwrappedTextView)
            NSLayoutConstraint.activate([
                unwrappedTextView.topAnchor.constraint(equalTo: horizontalScroll.contentLayoutGuide.topAnchor),
                unwrappedTextView.bottomAnchor.constraint(equalTo: horizontalScroll.contentLayoutGuide.bottomAnchor),
                unwrappedTextView.leadingAnchor.constraint(equalTo: horizontalScroll.contentLayoutGuide.leadingAnchor),
                unwrappedTextView.trailingAnchor.constraint(equalTo: horizontalScroll.contentLayoutGuide.trailingAnchor),
                unwrappedTextView.heightAnchor.constraint(equalTo: horizontalScroll.frameLayoutGuide.heightAnchor),
            ])

            contentStack.addArrangedSubview(wrappedTextView)
            contentStack.addArrangedSubview(horizontalScroll)
            refreshCodeDisplay()
        }

        let root = UIStackView(arrangedSubviews: [headerBar, divider, contentStack])
        root.axis = .vertical
        root.translatesAutoresizingMaskIntoConstraints = false
        addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: topAnchor),
            root.bottomAnchor.constraint(equalTo: bottomAnchor),
            root.leadingAnchor.constraint(equalTo: leadingAnchor),
            root.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static func utf8Prefix(_ text: String, maxBytes: Int) -> String {
        let utf8 = text.utf8
        guard utf8.count > maxBytes else { return text }
        var cut = utf8.index(utf8.startIndex, offsetBy: maxBytes)
        while cut > utf8.startIndex && (utf8[cut] & 0xC0) == 0x80 {
            cut = utf8.index(before: cut)
        }
        if let aligned = String.Index(cut, within: text) {
            return String(text[..<aligned])
        }
        return String(decoding: utf8[..<cut], as: UTF8.self)
    }

    private func makeLargeBodyBanner(totalBytes: Int64) -> UIView {
        let banner = UIView()
        banner.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.10)
        banner.layer.cornerRadius = 8
        banner.layer.cornerCurve = .continuous

        let iconConfig = UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        let icon = UIImageView(image: UIImage(systemName: "info.circle.fill", withConfiguration: iconConfig))
        icon.tintColor = .systemOrange
        icon.contentMode = .scaleAspectFit
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)

        let label = UILabel()
        label.text = "正文较大（约 \(Capture.formatBytes(totalBytes))），此处预览前 64 KB；复制或导出 HAR 包含完整已捕获内容"
        label.font = .preferredFont(forTextStyle: .caption1)
        label.textColor = .secondaryLabel
        label.numberOfLines = 0

        let stack = UIStackView(arrangedSubviews: [icon, label])
        stack.axis = .horizontal
        stack.alignment = .top
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        banner.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: banner.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: banner.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -10),
        ])
        return banner
    }

    private func configureCodeTextView(_ tv: UITextView) {
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = false
        tv.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        tv.textColor = .label
    }

    private func refreshCodeDisplay() {
        prettyButton?.setTitle(prettyMode ? "美化" : "原始", for: .normal)
        wrapButton?.setTitle(wrapLines ? "换行" : "不换行", for: .normal)
        largeBodyBanner?.isHidden = !(isPreviewTruncated || (prettyMode && isPrettyPreviewTruncated))

        let attributed: NSAttributedString
        if prettyMode, let pretty = prettyJSONPreviewText {
            attributed = JSONSyntaxHighlighter.highlight(pretty, fontSize: 12)
        } else {
            attributed = NSAttributedString(
                string: displayedText,
                attributes: [
                    .font: UIFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                    .foregroundColor: UIColor.label,
                ]
            )
        }

        if wrapLines {
            wrappedTextView.attributedText = attributed
            wrappedTextView.isHidden = false
            horizontalScroll.isHidden = true
        } else {
            unwrappedTextView.attributedText = attributed
            wrappedTextView.isHidden = true
            horizontalScroll.isHidden = false
        }
    }
}
