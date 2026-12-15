import Foundation
import ErosCore
import ErosNetworking

public enum ProfileStorageStatus: String, Sendable { case current, legacyFallback }
public enum ProfileError: Error, Sendable { case identityMismatch, duplicateIdentity, invalidProfile, busy, activeProfileRequiresGuest, existingProfile(ProfileID) }

/// A scheduling preference only. Even disabled requires a valid account binding.
public struct AccountVerificationInterval: RawRepresentable, Hashable, Sendable {
    public let rawValue: Int
    public static let everyLaunch = Self(minutes: -1)
    public static let disabled = Self(minutes: 0)
    public static let daily = Self(minutes: 1440)
    public static let allowedMinutes = 1...525_600

    private init(minutes: Int) { rawValue = minutes }
    public init?(rawValue: Int) {
        guard rawValue == Self.everyLaunch.rawValue || rawValue == Self.disabled.rawValue ||
            Self.allowedMinutes.contains(rawValue) else { return nil }
        self.rawValue = rawValue
    }
}

/// Secrets exist only inside the credential store; ProfileRecord is a projection.
struct SessionArchive: Codable {
    var version = 2
    var generation: UInt64 = 1
    var site: Site = .eh
    var account = ProfileIdentity.guestAccount
    var accounts: [String:AccountID] = [:]
    var cookies: [SessionCookie] = []
    var profiles: [ProfileRecord] = []
    var credentials: [String:[SessionCookie]] = [:]
    var activeProfileID: ProfileID?
    var localOnly=false
    var accessEvidence:[String:ProfileAccessEvidence]=[:]
    // Optional for older v2 checkpoints. Only a completed account-wide verification
    // can issue this binding. It never leaves the same Keychain checkpoint.
    var libraryProof: String?
    var verificationMinutes: [String: Int] = [:]
    var verificationInterval: AccountVerificationInterval {
        guard let id = activeProfileID, let minutes = verificationMinutes[id.value.uuidString],
              let interval = AccountVerificationInterval(rawValue: minutes) else { return .daily }
        return interval
    }
    var siteConfigurations: [StorageScope: String] = [:]
    private var pageCacheAuthorities: [AccountID: UUID]?
    private enum CodingKeys: CodingKey {case version,generation,site,account,accounts,cookies,profiles,credentials,activeProfileID,localOnly,accessEvidence,siteConfigurations,pageCacheAuthorities,libraryProof,verificationMinutes}

    var currentPageCacheAuthority: UUID? { pageCacheAuthorities?[account] }
    init() {}
    init(from decoder: any Decoder) throws {
        let c=try decoder.container(keyedBy:CodingKeys.self)
        version=try c.decode(Int.self,forKey:.version)
        guard version==1 || version==2 else { throw CredentialStoreError.invalidArchive }
        generation=try c.decode(UInt64.self,forKey:.generation);site=try c.decode(Site.self,forKey:.site)
        account=try c.decode(AccountID.self,forKey:.account);accounts=try c.decode([String:AccountID].self,forKey:.accounts)
        cookies=try c.decode([SessionCookie].self,forKey:.cookies)
        if version==2 {
            profiles=try c.decode([ProfileRecord].self,forKey:.profiles);credentials=try c.decode([String:[SessionCookie]].self,forKey:.credentials)
            activeProfileID=try c.decodeIfPresent(ProfileID.self,forKey:.activeProfileID)
            localOnly=try c.decodeIfPresent(Bool.self,forKey:.localOnly) ?? false
            accessEvidence=try c.decodeIfPresent([String:ProfileAccessEvidence].self,forKey:.accessEvidence) ?? [:]
            siteConfigurations = try c.decodeIfPresent([StorageScope: String].self, forKey: .siteConfigurations) ?? [:]
            let minutes = (try? c.decode([String: Int].self, forKey: .verificationMinutes)) ?? [:]
            let profileKeys = Set(profiles.map { $0.id.value.uuidString })
            verificationMinutes = minutes.filter { profileKeys.contains($0.key) && AccountVerificationInterval(rawValue: $0.value) != nil }
            libraryProof = try c.decodeIfPresent(String.self, forKey: .libraryProof)
            pageCacheAuthorities = try c.decodeIfPresent([AccountID: UUID].self, forKey: .pageCacheAuthorities)
        }
    }
    var activeProfile: ProfileRecord? { profiles.first{$0.id==activeProfileID} }
    func validate() throws {
        let owners = Set(accounts.values).union([ProfileIdentity.guestAccount])
        let cacheOwners = pageCacheAuthorities.map { Set($0.keys) } ?? []
        guard cacheOwners.isSubset(of: owners),
              generation<UInt64.max,accounts.count<=1024,profiles.count<=128,cookies.count<=200,
              Set(accounts.values).count==accounts.count,
              accounts.allSatisfy({!$0.key.isEmpty && $0.key.count<256 && $0.value != ProfileIdentity.guestAccount}),
              account==ProfileIdentity.guestAccount || accounts.values.contains(account),
              Set(profiles.map(\.id)).count==profiles.count,Set(profiles.map(\.accountID)).count==profiles.count,
              Set(profiles.map(\.credentialReference)).count==profiles.count,
              profiles.allSatisfy({accounts.values.contains($0.accountID)}),
              Set(credentials.keys)==Set(profiles.map{$0.credentialReference.value.uuidString}),
              Set(accessEvidence.keys).isSubset(of:Set(profiles.map{$0.id.value.uuidString})),
              accessEvidence.values.allSatisfy({$0.checkedAt.timeIntervalSince1970.isFinite}),
              credentials.values.allSatisfy({$0.count<=200}),
              siteConfigurations.count <= accounts.count * 2,
              Set(siteConfigurations.keys.map(\.accountID)).isSubset(of: Set(accounts.values)),
              siteConfigurations.values.allSatisfy(SiteConfigurationEndpoint.isProfileID) else { throw CredentialStoreError.invalidArchive }
        for jar in [cookies]+Array(credentials.values) {
            guard Set(jar.map(\.key)).count==jar.count else { throw CredentialStoreError.invalidArchive }
            for c in jar { _=try SessionCookie(name:c.name,value:c.value,domain:c.domain,path:c.path,secure:c.secure,httpOnly:c.httpOnly,hostOnly:c.hostOnly,expires:c.expires) }
        }
        if version==2 {
            if account==ProfileIdentity.guestAccount {guard activeProfileID==nil else{throw CredentialStoreError.invalidArchive}}
            else {guard let activeProfile,activeProfile.accountID==account,activeProfile.selectedSite==site,
                        credentials[activeProfile.credentialReference.value.uuidString]==cookies else{throw CredentialStoreError.invalidArchive}}
        }
    }
    mutating func bindCurrent() throws {
        guard account != ProfileIdentity.guestAccount else { activeProfileID=nil;return }
        guard accounts.values.contains(account) else { throw ProfileError.invalidProfile }
        let profile: ProfileRecord
        if let existing=profiles.first(where:{$0.accountID==account}) {profile=try existing.selecting(site)}
        else {profile=try ProfileRecord(id:ProfileID(UUID()),displayName:profiles.isEmpty ? "默认账号" : "账号 \(profiles.count+1)",accountID:account,selectedSite:site,credentialReference:CredentialReference(UUID()),createdAt:Date());profiles.append(profile)}
        activeProfileID=profile.id
        if let i=profiles.firstIndex(where:{$0.id==profile.id}) {profiles[i]=profile}
        credentials[profile.credentialReference.value.uuidString]=cookies
    }
    mutating func prepareForSaving() throws {
        version = 2
        try bindCurrent()
        if currentPageCacheAuthority == nil {
            var authorities = pageCacheAuthorities ?? [:]
            authorities[account] = UUID()
            pageCacheAuthorities = authorities
        }
        try validate()
    }

    mutating func revokePageCacheAuthority(for owner: AccountID) {
        pageCacheAuthorities?[owner] = nil
    }

    mutating func revokeActiveCredentials() {
        revokePageCacheAuthority(for: account)
        if let profile=activeProfile {credentials[profile.credentialReference.value.uuidString]=[]}
        libraryProof = nil
        activeProfileID=nil;account=ProfileIdentity.guestAccount;cookies=[];localOnly=false
    }
}

extension SessionArchive {
    /// Check both the site root and protected settings. A path-scoped credential
    /// must not prove a different identity for a list, API call or download.
    func libraryBinding(at now: Date) -> String? {
        guard version == 2, !localOnly, let profile = activeProfile, profile.accountID == account,
              let evidence = accessEvidence[profile.id.value.uuidString], evidence.eh == .verified,
              site != .ex || evidence.ex == .verified,
              let subject = accounts.first(where: { $0.value == account })?.key,
              let member = UInt64(subject), member > 0, String(member) == subject else { return nil }
        for checkedSite in [Site.eh, .ex] where checkedSite == .eh || evidence.ex == .verified {
            let url = SiteConfigurationEndpoint.url(for: checkedSite)
            let matching = cookies.filter { $0.domain == url.host }
            for name in ["ipb_member_id", "ipb_pass_hash"] {
                let group = matching.filter { $0.name == name }
                guard group.count == 1, let value = group.first, value.path == "/",
                      value.matches(url, now: now), !value.value.isEmpty,
                      name != "ipb_member_id" || value.value == subject else { return nil }
            }
            if checkedSite == .ex {
                let tokens = matching.filter { $0.name == "igneous" }
                guard tokens.count <= 1 else { return nil }
                if let token = tokens.first {
                    guard token.matches(url, now: now), token.path == "/",
                          !["", "deleted", "mystery"].contains(token.value) else { return nil }
                }
            }
        }
        // Hash length-delimited fields. Ignore only expiry extensions of the same
        // live credential and non-identity cookies. Never persist a second cookie jar.
        var hash = StreamingSHA256()
        func append(_ field: String) {
            hash.update(Data(String(field.utf8.count).utf8))
            hash.update(Data([58]))
            hash.update(Data(field.utf8))
        }
        append(profile.id.value.uuidString)
        append(profile.credentialReference.value.uuidString)
        append(account.value.uuidString)
        append(subject)
        append(evidence.ex.rawValue)
        append(String(evidence.checkedAt.timeIntervalSinceReferenceDate.bitPattern))
        for entry in SiteReadSession.identity(cookies) {
            append(entry.key)
            append(entry.value)
            append(String(entry.secure))
            append(String(entry.httpOnly))
            append(String(entry.hostOnly))
        }
        return hash.finalized()
    }
}
