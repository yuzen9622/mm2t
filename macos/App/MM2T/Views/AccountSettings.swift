import MM2TApp
import MM2TProviders
import SwiftUI

struct CollabAccountSettings: View {
    let account: CollabAccount
    let people: VoiceprintsModel
    var showsPlan = false
    @State private var draft = AccountAvatarDraft()
    @State private var saveError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let user = account.user {
                HStack(spacing: 12) {
                    AccountAvatar(photo: draft.photo(account), size: draft.pending ? 56 : 40)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: user.name).font(Typo.bodyStrong)
                        Text(verbatim: user.email).foregroundStyle(Palette.secondary)
                        AccountAvatarActions(account: account, draft: draft) { saveError = nil }
                        if showsPlan, let name = account.planName {
                            Text(verbatim: name).font(Typo.captionStrong).foregroundStyle(Palette.secondary)
                        }
                    }
                    Spacer()
                    PillButton("Sign Out") { Task { await account.signOut() } }
                        .disabled(account.busy)
                }
                if draft.pending {
                    HStack {
                        Text(draft.restoring ? "Restore Login Photo" : "Update Account Photo").font(Typo.captionStrong)
                        Spacer()
                        PillButton("Cancel") { draft.clear() }
                        PillButton("Confirm", kind: .primary) {
                            Task {
                                guard await draft.save(to: account) else { return }
                                do { try await people.useAccountAvatar() }
                                catch { saveError = error.localizedDescription }
                            }
                        }
                    }
                    .disabled(account.busy || draft.loading)
                }
                if let problem = draft.error ?? saveError {
                    Text(verbatim: problem).font(Typo.caption).foregroundStyle(Palette.danger)
                }
                if let quota = account.quota { SharedMeetingsQuota(quota: quota) }
                if let plan = account.plan { PlanUsage(plan: plan, account: account) }
            } else {
                HStack(spacing: 12) {
                    AccountAvatar(size: 40)
                    AccountSignInButtons(account: account)
                    Spacer(minLength: 0)
                }
            }
            AccountErrorLine(account: account)
        }
        .onChange(of: account.user?.id) { draft.clear(); saveError = nil }
        .task(id: account.user?.id) {
            if account.user != nil { await account.refreshProfile() }
        }
    }
}

struct SharedMeetingsQuota: View {
    let quota: CollabProfile.Quota

    var body: some View {
        UsageBar(title: "Shared meetings this month", value: String(localized: "\(quota.used) / \(quota.limit)"),
                 fraction: UsageBar.fraction(used: quota.used, limit: quota.limit))
    }
}

struct PlanUsage: View {
    let plan: CollabPlan
    let account: CollabAccount
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            UsageBar.transcription(plan: plan)
            if plan.name == "standard" || plan.name == "pro" {
                Text("mm2t cloud captions and transcription share minutes. Overlapping audio counts once. Local processing uses no minutes.")
                    .font(Typo.caption).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let limit = plan.asksLimit {
                UsageBar(title: "Questions this month", value: String(localized: "\(plan.asksUsed) / \(limit)"),
                         fraction: UsageBar.fraction(used: plan.asksUsed, limit: limit))
            }
            if let stored = plan.storedMeetings, let limit = stored.limit, limit > 0 {
                HStack {
                    Text("Cloud storage")
                    Spacer(minLength: 8)
                    Text("\(stored.used?.formatted() ?? "—") / \(limit.formatted()) meetings")
                        .monospacedDigit().foregroundStyle(Palette.secondary).fixedSize()
                }
                .accessibilityElement(children: .combine)
            }
            if plan.status == "past_due" {
                Text("Payment didn't go through.").font(Typo.caption).foregroundStyle(Palette.danger)
            }
            HStack {
                changeDate.font(Typo.caption).foregroundStyle(Palette.secondary)
                Spacer(minLength: 8)
                PillButton("Manage Account") {
                    Task { await account.openAccountPage { openURL($0) } }
                }
                .disabled(account.busy)
            }
        }
    }

    private var changeDate: Text {
        if let change = plan.scheduledChange {
            let name = CollabPlan.displayName(for: change.plan) ?? change.plan
            return Text("Changes to \(name) on \(change.at.formatted(date: .abbreviated, time: .omitted))")
        }
        return Text("Resets on \(plan.periodEnd.formatted(date: .abbreviated, time: .omitted))")
    }
}

struct UsageBar: View {
    let title: LocalizedStringKey
    let value: String
    let fraction: Double

    static func fraction(used: Int, limit: Int) -> Double {
        guard limit > 0 else { return 0 }
        return min(1, max(0, Double(used) / Double(limit)))
    }

    static func transcription(plan: CollabPlan) -> Self {
        Self(title: "Cloud audio this month", value: String(localized: "\(plan.usedMinutes) / \(plan.minutesLimit) min"),
             fraction: fraction(used: plan.usedMinutes, limit: plan.minutesLimit))
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text(title)
                Spacer(minLength: 8)
                Text(verbatim: value)
                    .monospacedDigit()
                    .foregroundStyle(Palette.secondary)
                    .fixedSize()
            }
            GeometryReader { bar in
                Capsule().fill(Palette.tonal)
                    .overlay(alignment: .leading) {
                        Capsule().fill(Palette.orange).frame(width: bar.size.width * fraction)
                    }
            }
            .frame(height: 4)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }
}

struct AccountSignInButtons: View {
    let account: CollabAccount

    var body: some View {
        HStack(spacing: 8) {
            PillButton("Sign in with Google", icon: "brand-google") { Task { await account.signIn(.google) } }
            PillButton("Sign in with Apple", icon: "brand-apple") { Task { await account.signIn(.apple) } }
        }
        .disabled(account.busy)
    }
}

struct AccountErrorLine: View {
    let account: CollabAccount

    var body: some View {
        if let error = account.error {
            Text(verbatim: error.collabMessage).font(Typo.caption).foregroundStyle(Palette.danger)
        }
    }
}
