import SwiftUI

struct SmartAttributesTableView: View {
    let attributes: [SmartAttribute]
    @State private var searchText: String = ""

    private var filteredAttributes: [SmartAttribute] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return attributes }
        return attributes.filter { attr in
            attr.name.localizedCaseInsensitiveContains(query) ||
            attr.englishName.localizedCaseInsensitiveContains(query) ||
            attr.code.localizedCaseInsensitiveContains(query) ||
            attr.displayValue.localizedCaseInsensitiveContains(query) ||
            attr.description.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("S.M.A.R.T. 详细属性", systemImage: "list.bullet.rectangle.portrait")
                    .font(.headline)

                Text("共 \(filteredAttributes.count) 项")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06), in: Capsule())

                Spacer()

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("搜索属性名称 / ID...", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.caption)
                        .frame(width: 170)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            }

            VStack(spacing: 0) {
                // Table Header
                HStack(spacing: 12) {
                    Text("状态")
                        .frame(width: 34, alignment: .center)
                    Text("ID")
                        .frame(width: 44, alignment: .leading)
                    Text("属性名称")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("解析值")
                        .frame(width: 180, alignment: .trailing)
                    Text("原始值")
                        .frame(width: 135, alignment: .trailing)
                    Text("参考阈值")
                        .frame(width: 72, alignment: .trailing)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color.primary.opacity(0.04))

                Divider()

                if filteredAttributes.isEmpty {
                    Text("没有匹配的属性项")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                } else {
                    ForEach(Array(filteredAttributes.enumerated()), id: \.element.id) { index, attr in
                        HStack(spacing: 12) {
                            Circle()
                                .fill(attr.severity.color)
                                .frame(width: 9, height: 9)
                                .frame(width: 34, alignment: .center)

                            Text(attr.code)
                                .font(.caption.monospaced().weight(.medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 44, alignment: .leading)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(attr.name)
                                        .font(.system(size: 12.5, weight: .medium))
                                    Text(attr.englishName)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                }
                                Text(attr.description)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            Text(attr.displayValue)
                                .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                                .foregroundStyle(attr.severity == .normal ? .primary : attr.severity.color)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 180, alignment: .trailing)

                            Text(attr.rawValue)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .frame(width: 135, alignment: .trailing)

                            Text(attr.threshold ?? "-")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .frame(width: 72, alignment: .trailing)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(
                            attr.severity != .normal
                                ? attr.severity.color.opacity(0.06)
                                : (index % 2 == 1 ? Color.primary.opacity(0.018) : Color.clear)
                        )

                        if index < filteredAttributes.count - 1 {
                            Divider().opacity(0.5)
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.primary.opacity(0.07), lineWidth: 1)
                )
        )
    }
}
