import UIKit

/// HAR export sheet: filter, preview and share. Present inside a `UINavigationController`.
@MainActor
final class HARExportViewController: UIViewController {
    private struct FormSection {
        let header: String?
        let footer: String?
        let cells: [UITableViewCell]
    }

    let context: HARExportContext

    private var options = HARExportOptions()
    private var stats: HARExportPreviewStats?
    private var isExporting = false

    private var statsTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var sharedFileURL: URL?

    private let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private let exportButton = UIButton(type: .system)
    private lazy var toast = ToastPresenter(hostView: view)

    // The form is short and static, so cells are owned here instead of being recycled.
    // This keeps the text field focused while statistics refresh.
    private var sections: [FormSection] = []
    private let summaryCell = HARSummaryCell(style: .default, reuseIdentifier: nil)
    private let presetsCell = HARPresetChipsCell(style: .default, reuseIdentifier: nil)
    private let keywordCell = HARKeywordCell(style: .default, reuseIdentifier: nil)
    private var categoryCells: [CaptureResourceCategory: HARSwitchCell] = [:]
    private let onlySuccessfulCell = HARSwitchCell(style: .default, reuseIdentifier: nil)

    init(context: HARExportContext) {
        self.context = context
        super.init(nibName: nil, bundle: nil)

        // Start from what the user already filtered in the list.
        let base = context.baseFilterCriteria
        options.scope = base.hasQuickOrSearchFilter ? .currentFilter : .entireSession
        options.excludedCategories = base.excludedCategories.union([.tunnel])
        options.excludedHostKeywords = base.excludedKeywords
        options.onlySuccessful = base.onlySuccessful
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        statsTask?.cancel()
        exportTask?.cancel()
        if let sharedFileURL {
            HARExporter.cleanupTemporaryFile(sharedFileURL)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "导出 HAR"
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemGroupedBackground

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "取消",
            style: .plain,
            target: self,
            action: #selector(cancelTapped)
        )
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "导出",
            style: .done,
            target: self,
            action: #selector(exportTapped)
        )

        buildSections()
        configureLayout()
        syncFilterControls(animated: false)
        updateExportControls()
        refreshStats(debounced: false)
    }

    // MARK: - Layout

    private func configureLayout() {
        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52
        tableView.keyboardDismissMode = .interactive

        exportButton.translatesAutoresizingMaskIntoConstraints = false
        exportButton.addTarget(self, action: #selector(exportTapped), for: .touchUpInside)

        view.addSubview(tableView)
        view.addSubview(exportButton)

        let tableLeading = tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor)
        tableLeading.priority = UILayoutPriority(999)
        let tableTrailing = tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        tableTrailing.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            tableView.topAnchor.constraint(equalTo: view.topAnchor),
            tableView.bottomAnchor.constraint(equalTo: exportButton.topAnchor, constant: -10),
            tableLeading,
            tableTrailing,
            // iPad 横屏：内容列最宽 760pt 居中
            tableView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            tableView.widthAnchor.constraint(lessThanOrEqualToConstant: 760),

            exportButton.leadingAnchor.constraint(equalTo: tableView.leadingAnchor, constant: 20),
            exportButton.trailingAnchor.constraint(equalTo: tableView.trailingAnchor, constant: -20),
            // 键盘收起时该参考线位于安全区底部
            exportButton.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -10),
        ])
    }

    private func buildSections() {
        sections = [FormSection(header: "导出预览", footer: nil, cells: [summaryCell])]

        if context.baseFilterCriteria.hasQuickOrSearchFilter {
            let scopeCell = HARScopeCell(style: .default, reuseIdentifier: nil)
            scopeCell.configure(scope: options.scope)
            scopeCell.onChange = { [weak self] scope in
                self?.updateOptions { $0.scope = scope }
            }
            sections.append(FormSection(header: "导出范围", footer: nil, cells: [scopeCell]))
        }

        presetsCell.onSelect = { [weak self] preset in
            self?.applyPreset(preset)
        }
        sections.append(FormSection(header: "快捷过滤", footer: nil, cells: [presetsCell]))

        let categories = CaptureResourceCategory.excludableOrder
            .filter { $0 != .tunnel }
            .map { category -> HARSwitchCell in
                let cell = HARSwitchCell(style: .default, reuseIdentifier: nil)
                cell.configure(title: category.title, symbolName: category.symbolName)
                cell.onToggle = { [weak self] isExcluded in
                    guard let self else { return }
                    var excluded = self.options.excludedCategories
                    if isExcluded {
                        excluded.insert(category)
                    } else {
                        excluded.remove(category)
                    }
                    self.updateOptions { $0.excludedCategories = excluded }
                }
                categoryCells[category] = cell
                return cell
            }
        sections.append(FormSection(
            header: "排除资源类型",
            footer: "打开开关后，该类型的请求不会被导出。非 HTTP 隧道/TLS 记录不纳入标准 HAR。",
            cells: categories
        ))

        keywordCell.onChange = { [weak self] text in
            let keywords = CaptureFilterCriteria.parseKeywords(text)
            guard let self, keywords != self.options.excludedHostKeywords else { return }
            self.updateOptions { $0.excludedHostKeywords = keywords }
        }
        sections.append(FormSection(
            header: "按域名 / 关键词排除",
            footer: "域名或路径包含任一关键词的请求不会被导出。",
            cells: [keywordCell]
        ))

        sections.append(FormSection(header: "导出选项", footer: nil, cells: makeOptionCells()))
    }

    private func makeOptionCells() -> [UITableViewCell] {
        let bodies = HARSwitchCell(style: .default, reuseIdentifier: nil)
        bodies.configure(title: "包含请求体与响应体")
        bodies.setOn(options.includeBodies, animated: false)
        bodies.onToggle = { [weak self] isOn in
            self?.updateOptions { $0.includeBodies = isOn }
        }

        let redact = HARSwitchCell(style: .default, reuseIdentifier: nil)
        redact.configure(
            title: "脱敏敏感信息（Cookie / Token）",
            subtitle: "遮盖认证头、Cookie、URL 及表单中的敏感参数（multipart 表单将省略正文）。JSON 等其他正文不会脱敏，分享前请自行确认。"
        )
        redact.setOn(options.redactSensitiveData, animated: false)
        redact.onToggle = { [weak self] isOn in
            self?.updateOptions { $0.redactSensitiveData = isOn }
        }

        onlySuccessfulCell.configure(title: "仅导出成功请求（2xx / 3xx）")
        onlySuccessfulCell.onToggle = { [weak self] isOn in
            self?.updateOptions { $0.onlySuccessful = isOn }
        }

        let pretty = HARSwitchCell(style: .default, reuseIdentifier: nil)
        pretty.configure(title: "格式化 JSON（便于阅读）", subtitle: "仅缩进 HAR 结构，不改动抓包正文。")
        pretty.setOn(options.prettyPrinted, animated: false)
        pretty.onToggle = { [weak self] isOn in
            self?.updateOptions { $0.prettyPrinted = isOn }
        }

        return [bodies, redact, onlySuccessfulCell, pretty]
    }

    // MARK: - Options

    private func updateOptions(_ change: (inout HARExportOptions) -> Void) {
        change(&options)
        presetsCell.configure(selected: selectedPreset)
        refreshStats(debounced: true)
    }

    private func applyPreset(_ preset: ResourceExclusionPreset) {
        // 非 HTTP 隧道记录始终不纳入标准 HAR 导出
        options.excludedCategories = preset.excludedCategories.union([.tunnel])
        if preset == ResourceExclusionPreset.none {
            // 「重置」清除本页全部过滤条件，而不只是资源类型
            options.excludedHostKeywords = []
            options.onlySuccessful = false
        }
        syncFilterControls(animated: true)
        refreshStats(debounced: false)
    }

    private var selectedPreset: ResourceExclusionPreset? {
        let effective = options.excludedCategories.subtracting([.tunnel])
        let match = ResourceExclusionPreset.allCases.first {
            $0.excludedCategories.subtracting([.tunnel]) == effective
        }
        if match == ResourceExclusionPreset.none, !options.excludedHostKeywords.isEmpty || options.onlySuccessful {
            return nil
        }
        return match
    }

    /// Pushes `options` into every control that a preset can change.
    private func syncFilterControls(animated: Bool) {
        for (category, cell) in categoryCells {
            cell.setOn(options.excludedCategories.contains(category), animated: animated)
        }
        onlySuccessfulCell.setOn(options.onlySuccessful, animated: animated)
        if CaptureFilterCriteria.parseKeywords(keywordCell.keywordText) != options.excludedHostKeywords {
            keywordCell.keywordText = options.excludedHostKeywords.joined(separator: " ")
        }
        presetsCell.configure(selected: selectedPreset)
    }

    // MARK: - Statistics

    private func refreshStats(debounced: Bool) {
        statsTask?.cancel()
        let context = self.context
        let options = self.options
        statsTask = Task { [weak self] in
            if debounced {
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) {
                HARExporter.previewStats(context: context, options: options)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.applyStats(result)
        }
    }

    private func applyStats(_ newStats: HARExportPreviewStats) {
        stats = newStats
        for (category, cell) in categoryCells {
            cell.setCount(newStats.categoryCounts[category] ?? 0)
        }
        summaryCell.configure(stats: newStats, droppedCount: context.droppedInExtensionCount)
        // Lets the summary row grow or shrink without reloading (which would end text editing).
        UIView.performWithoutAnimation {
            tableView.performBatchUpdates(nil)
        }
        updateExportControls()
    }

    private func updateExportControls() {
        let count = stats?.includedCount ?? 0
        let canExport = count > 0 && !isExporting

        var config = UIButton.Configuration.filled()
        config.buttonSize = .large
        config.cornerStyle = .large
        config.imagePadding = 8
        config.showsActivityIndicator = isExporting
        config.title = isExporting ? "正在导出…" : "导出 HAR（\(count) 条）"
        exportButton.configuration = config
        exportButton.isEnabled = canExport
        navigationItem.rightBarButtonItem?.isEnabled = canExport
    }

    // MARK: - Export

    private func setExporting(_ exporting: Bool) {
        isExporting = exporting
        tableView.isUserInteractionEnabled = !exporting
        isModalInPresentation = exporting
        navigationController?.isModalInPresentation = exporting
        updateExportControls()
    }

    @objc private func cancelTapped() {
        exportTask?.cancel()
        dismiss(animated: true)
    }

    @objc private func exportTapped() {
        guard !isExporting else { return }
        // Commits any pending keyword input before the options are frozen.
        view.endEditing(true)
        discardSharedFile()
        setExporting(true)

        let context = self.context
        let options = self.options
        exportTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) { () throws -> HARExportResult in
                try HARExporter.exportToTemporaryFile(
                    captures: context.resolvedCaptures(for: options),
                    options: options
                )
            }
            do {
                let result = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard let self, !Task.isCancelled else {
                    HARExporter.cleanupTemporaryFile(result.fileURL)
                    return
                }
                self.setExporting(false)
                self.presentShareSheet(for: result)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.setExporting(false)
                self.presentExportError(error)
            }
        }
    }

    private func presentShareSheet(for result: HARExportResult) {
        sharedFileURL = result.fileURL
        let activity = UIActivityViewController(activityItems: [result.fileURL], applicationActivities: nil)
        // iPad 上必须指定弹出锚点，否则会崩溃
        if let popover = activity.popoverPresentationController {
            popover.sourceView = exportButton
            popover.sourceRect = exportButton.bounds
        }
        activity.completionWithItemsHandler = { [weak self] activityType, completed, _, error in
            // Backing out of a single activity (e.g. "Save to Files") returns to the share sheet,
            // which still needs the file. A nil type means the sheet itself was closed.
            guard completed || activityType == nil || error != nil else { return }
            HARExporter.cleanupTemporaryFile(result.fileURL)
            guard let self else { return }
            self.sharedFileURL = nil
            if completed {
                self.finish(with: result)
            } else if let error {
                self.presentExportError(error)
            }
        }
        present(activity, animated: true)
    }

    private func finish(with result: HARExportResult) {
        Haptics.success()
        // The toast is hosted by the window, so it outlives this sheet.
        toast.show("已导出 \(result.exportedCount) 条请求（\(Capture.formatBytes(result.fileSizeBytes))）")
        if let presenter = presentingViewController {
            presenter.dismiss(animated: true)
        }
    }

    private func presentExportError(_ error: Error) {
        let alert = UIAlertController(
            title: "导出失败",
            message: error.localizedDescription,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "好", style: .default))
        if presentedViewController != nil {
            // The share sheet may still be on screen when an activity reports a failure.
            dismiss(animated: true) { [weak self] in
                self?.present(alert, animated: true)
            }
        } else {
            present(alert, animated: true)
        }
    }

    private func discardSharedFile() {
        guard let url = sharedFileURL else { return }
        sharedFileURL = nil
        HARExporter.cleanupTemporaryFile(url)
    }
}

// MARK: - Table

extension HARExportViewController: UITableViewDataSource, UITableViewDelegate {
    func numberOfSections(in tableView: UITableView) -> Int {
        sections.count
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        sections[section].cells.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        sections[indexPath.section].cells[indexPath.row]
    }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        sections[section].header
    }

    func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        sections[section].footer
    }
}

// MARK: - Cells

private final class HARSummaryCell: UITableViewCell {
    private let headlineLabel = UILabel()
    private let detailLabel = UILabel()
    private let warningIcon = UIImageView(image: UIImage(systemName: "exclamationmark.triangle.fill"))
    private let warningLabel = UILabel()
    private let warningRow = UIStackView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none

        headlineLabel.font = .systemFont(
            ofSize: UIFont.preferredFont(forTextStyle: .title3).pointSize,
            weight: .semibold
        )
        headlineLabel.textColor = .label
        headlineLabel.numberOfLines = 0
        headlineLabel.text = "正在统计…"

        detailLabel.font = .preferredFont(forTextStyle: .subheadline)
        detailLabel.textColor = .secondaryLabel
        detailLabel.numberOfLines = 0
        detailLabel.text = " "

        warningIcon.tintColor = .systemOrange
        warningIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
        warningIcon.setContentHuggingPriority(.required, for: .horizontal)
        warningIcon.setContentCompressionResistancePriority(.required, for: .horizontal)

        warningLabel.font = .preferredFont(forTextStyle: .footnote)
        warningLabel.textColor = .systemOrange
        warningLabel.numberOfLines = 0

        warningRow.addArrangedSubview(warningIcon)
        warningRow.addArrangedSubview(warningLabel)
        warningRow.axis = .horizontal
        warningRow.alignment = .top
        warningRow.spacing = 6
        warningRow.isHidden = true

        let stack = UIStackView(arrangedSubviews: [headlineLabel, detailLabel, warningRow])
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -14),
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(stats: HARExportPreviewStats, droppedCount: Int64) {
        headlineLabel.text = "将导出 \(stats.includedCount) / 共 \(stats.totalCount) 条请求"
        detailLabel.text = stats.includedCount > 0
            ? "已过滤 \(stats.excludedCount) 条 · 预计体积约 \(Capture.formatBytes(stats.estimatedFileBytes))"
            : "已过滤 \(stats.excludedCount) 条 · 没有符合条件的请求，请放宽过滤条件"

        var warnings: [String] = []
        if stats.truncatedBodyCount > 0 {
            warnings.append("\(stats.truncatedBodyCount) 条请求的正文被截断或解压失败，导出内容不完整")
        }
        if stats.evictedBodyCount > 0 {
            warnings.append("\(stats.evictedBodyCount) 条请求的正文已被回收，仅保留请求头等信息")
        }
        if droppedCount > 0 {
            warnings.append("捕获期间有 \(droppedCount) 条请求因内存限制被丢弃，无法导出")
        }
        warningLabel.text = warnings.joined(separator: "\n")
        warningRow.isHidden = warnings.isEmpty
    }
}

private final class HARScopeCell: UITableViewCell {
    var onChange: ((HARExportScope) -> Void)?

    private static let scopes: [HARExportScope] = [.currentFilter, .entireSession]
    private let control = UISegmentedControl(items: ["仅当前筛选", "整个会话"])

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = .clear
        contentView.backgroundColor = .clear

        control.addAction(UIAction { [weak self] _ in
            guard let self, Self.scopes.indices.contains(self.control.selectedSegmentIndex) else { return }
            self.onChange?(Self.scopes[self.control.selectedSegmentIndex])
        }, for: .valueChanged)
        control.translatesAutoresizingMaskIntoConstraints = false

        contentView.addSubview(control)
        NSLayoutConstraint.activate([
            control.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 2),
            control.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -2),
            control.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            control.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(scope: HARExportScope) {
        control.selectedSegmentIndex = Self.scopes.firstIndex(of: scope) ?? 0
    }
}

private final class HARPresetChipsCell: UITableViewCell {
    var onSelect: ((ResourceExclusionPreset) -> Void)?

    private let scrollView = UIScrollView()
    private let stackView = UIStackView()
    private var buttons: [ResourceExclusionPreset: UIButton] = [:]

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = .clear
        contentView.backgroundColor = .clear

        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        stackView.axis = .horizontal
        stackView.spacing = 8
        stackView.alignment = .center
        stackView.translatesAutoresizingMaskIntoConstraints = false

        scrollView.addSubview(stackView)
        contentView.addSubview(scrollView)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 2),
            scrollView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -2),
            scrollView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            scrollView.heightAnchor.constraint(equalToConstant: 34),

            stackView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            stackView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            stackView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 2),
            stackView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -2),
            stackView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
        ])

        for preset in ResourceExclusionPreset.allCases {
            let button = UIButton(type: .system)
            button.layer.cornerRadius = 15
            button.layer.cornerCurve = .continuous
            button.clipsToBounds = true
            button.accessibilityHint = preset.title
            button.addAction(UIAction { [weak self] _ in
                Haptics.selection()
                self?.onSelect?(preset)
            }, for: .touchUpInside)
            stackView.addArrangedSubview(button)
            buttons[preset] = button
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(selected: ResourceExclusionPreset?) {
        for (preset, button) in buttons {
            let isSelected = (preset == selected)
            let title = NSAttributedString(
                string: preset.shortTitle,
                attributes: [
                    .font: UIFont.systemFont(ofSize: 12, weight: .semibold),
                    .foregroundColor: isSelected ? UIColor.white : UIColor.label,
                ]
            )
            var config = UIButton.Configuration.plain()
            config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 13, bottom: 6, trailing: 13)
            config.attributedTitle = AttributedString(title)
            button.configuration = config
            button.backgroundColor = isSelected ? tintColor : .secondarySystemGroupedBackground
            button.accessibilityTraits = isSelected ? [.button, .selected] : .button
        }
    }
}

private final class HARSwitchCell: UITableViewCell {
    var onToggle: ((Bool) -> Void)?

    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let countLabel = UILabel()
    private let toggleSwitch = UISwitch()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none

        iconView.contentMode = .center
        iconView.tintColor = .secondaryLabel
        iconView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body)
        // Below required, so it yields when the stack view collapses the hidden icon.
        let iconWidth = iconView.widthAnchor.constraint(equalToConstant: 28)
        iconWidth.priority = UILayoutPriority(999)
        iconView.isHidden = true

        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.textColor = .label
        titleLabel.numberOfLines = 0

        subtitleLabel.font = .preferredFont(forTextStyle: .footnote)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.numberOfLines = 0
        subtitleLabel.isHidden = true

        countLabel.font = .monospacedDigitSystemFont(
            ofSize: UIFont.preferredFont(forTextStyle: .subheadline).pointSize,
            weight: .regular
        )
        countLabel.textColor = .secondaryLabel
        countLabel.isHidden = true
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        textStack.axis = .vertical
        textStack.spacing = 2

        let row = UIStackView(arrangedSubviews: [iconView, textStack, countLabel])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false

        toggleSwitch.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            Haptics.selection()
            self.onToggle?(self.toggleSwitch.isOn)
        }, for: .valueChanged)
        accessoryView = toggleSwitch

        contentView.addSubview(row)
        NSLayoutConstraint.activate([
            iconWidth,
            row.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
            row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(title: String, subtitle: String? = nil, symbolName: String? = nil) {
        titleLabel.text = title
        subtitleLabel.text = subtitle
        subtitleLabel.isHidden = subtitle == nil
        iconView.image = symbolName.flatMap { UIImage(systemName: $0) }
        iconView.isHidden = symbolName == nil
        toggleSwitch.accessibilityLabel = title
    }

    func setOn(_ isOn: Bool, animated: Bool) {
        if toggleSwitch.isOn != isOn {
            toggleSwitch.setOn(isOn, animated: animated)
        }
    }

    func setCount(_ count: Int) {
        countLabel.text = "\(count) 条"
        countLabel.textColor = count > 0 ? .secondaryLabel : .tertiaryLabel
        countLabel.isHidden = false
    }
}

private final class HARKeywordCell: UITableViewCell, UITextFieldDelegate {
    var onChange: ((String) -> Void)?

    var keywordText: String {
        get { textField.text ?? "" }
        set { textField.text = newValue }
    }

    private let textField = UITextField()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none

        textField.placeholder = "输入要排除的域名或路径，逗号或空格分隔"
        textField.font = .preferredFont(forTextStyle: .body)
        textField.adjustsFontSizeToFitWidth = true
        textField.minimumFontSize = 12
        textField.clearButtonMode = .always
        textField.autocapitalizationType = .none
        textField.autocorrectionType = .no
        textField.spellCheckingType = .no
        textField.smartQuotesType = .no
        textField.smartDashesType = .no
        textField.returnKeyType = .done
        textField.delegate = self
        textField.addAction(UIAction { [weak self] _ in
            // Ignore unconfirmed input-method text (e.g. pinyin still being composed).
            guard let self, self.textField.markedTextRange == nil else { return }
            self.onChange?(self.keywordText)
        }, for: [.editingChanged, .editingDidEnd])
        textField.translatesAutoresizingMaskIntoConstraints = false

        contentView.addSubview(textField)
        NSLayoutConstraint.activate([
            textField.topAnchor.constraint(equalTo: contentView.topAnchor),
            textField.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            textField.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            textField.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            textField.heightAnchor.constraint(greaterThanOrEqualToConstant: 46),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }
}
