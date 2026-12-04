import Foundation

// The Broken builds queue: GitHub Actions failures on the default branch,
// stuck Dependabot PRs, and Dependabot alerts no PR is fixing, in every
// repository whose CODEOWNERS gives one of the viewer's teams the whole
// repository.
// GraphQL has no workflow listing, so runs are read from the check suites of
// each default branch's newest commits.

/// Organizations, and teams in each, read for the viewer's teams.
let viewerTeamsLimit = 100
/// Default-branch commits whose runs are read: scheduled and Dependabot runs
/// stay on the commit that was the head when they ran.
let buildCommits = 10
/// Check suites read per commit, newest first.
let buildSuites = 50
/// Repositories per runs query; more than about 20 outruns GitHub's deadline.
let buildRepoBatch = 10
/// Open PRs read per repository, newest first, to find Dependabot's.
let buildPullRequests = 30
/// Dependabot's login as GraphQL reports it.
let dependabotLogin = "dependabot"
/// A Dependabot PR open this long is stuck, whatever its state: weekly
/// updates otherwise land in it rather than in a new PR.
let stuckAge: TimeInterval = 14 * 24 * 60 * 60
let failingRollups: Set<String> = ["FAILURE", "ERROR"]
/// Open Dependabot alerts read per repository, the newest.
let buildAlerts = 20
/// Dependabot's update errors that mean a PR already covers the alert.
let coveredUpdateErrors: Set<String> = [
  "pull_request_exists_for_security_update", "pull_request_exists_for_latest_version",
  "edited_pull_request_exists",
]
/// How long a new alert gets for Dependabot to open its PR.
let alertGrace: TimeInterval = 24 * 60 * 60
/// Repositories per CODEOWNERS query.
let ownersBatch = 50
/// How long the list of watched repositories is kept before it is looked up again.
let buildReposMaxAge = Duration.seconds(24 * 60 * 60)

/// Conclusions that say nothing about the workflow's health, so an older
/// result stands.
let ignoredConclusions: Set<String> = ["CANCELLED", "SKIPPED", "NEUTRAL", "STALE"]
let brokenConclusions: Set<String> = ["FAILURE", "TIMED_OUT", "STARTUP_FAILURE"]

/// The watched repositories' node ids, per credential.
actor BuildRepoCache {
  private var entry: (key: Int, ids: [String], at: ContinuousClock.Instant)?

  func ids(for credential: Credential) -> [String]? {
    guard let entry, entry.key == key(credential), ContinuousClock.now - entry.at < buildReposMaxAge else {
      return nil
    }
    return entry.ids
  }

  func store(_ ids: [String], for credential: Credential) {
    entry = (key(credential), ids, .now)
  }

  private func key(_ credential: Credential) -> Int {
    var hasher = Hasher()
    hasher.combine(credential.host)
    hasher.combine(credential.token)
    return hasher.finalize()
  }
}

/// A team as CODEOWNERS names it: `@org/slug`.
struct Team: Hashable, Sendable {
  var org: String
  var slug: String

  var handle: String { "@\(org)/\(slug)".lowercased() }
}

/// Whether the last `*` rule in a CODEOWNERS file names one of `owners`,
/// given lowercased.
func ownsEverything(_ codeowners: String, owners: Set<String>) -> Bool {
  let rule =
    codeowners
    .split(whereSeparator: \.isNewline)
    .map { $0.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? "" }
    .map { $0.split(whereSeparator: \.isWhitespace) }
    .last { $0.first == "*" }
  return rule?.dropFirst().contains { owners.contains($0.lowercased()) } ?? false
}

/// A JSON string is a valid GraphQL string literal.
private func literal<T: Encodable>(_ value: T) -> String {
  let encoder = JSONEncoder()
  encoder.outputFormatting = .withoutEscapingSlashes
  return String(decoding: (try? encoder.encode(value)) ?? Data("null".utf8), as: UTF8.self)
}

/// Identity alone: the viewer's login, which the teams query filters by.
let viewerQuery = "query { viewer { login url } }"

/// The teams `login` is on, in each of the viewer's organizations.
func viewerTeamsQuery(login: String) -> String {
  """
  query {
    viewer { login url }
    memberships: viewer {
      organizations(first: \(viewerTeamsLimit)) {
        nodes { login teams(first: \(viewerTeamsLimit), userLogins: [\(literal(login))]) { nodes { slug } } }
      }
    }
  }
  """
}

func teamReposQuery(_ team: Team, after cursor: String?) -> String {
  """
  query {
    viewer { login url }
    organization(login: \(literal(team.org))) {
      team(slug: \(literal(team.slug))) {
        repositories(first: 100, after: \(literal(cursor))) {
          pageInfo { hasNextPage endCursor }
          edges { permission node { id isArchived } }
        }
      }
    }
  }
  """
}

/// GitHub reads the first CODEOWNERS of these it finds.
func ownersQuery(_ ids: [String]) -> String {
  """
  query {
    viewer { login url }
    nodes(ids: \(literal(ids))) {
      ... on Repository {
        id
        github: object(expression: "HEAD:.github/CODEOWNERS") { ... on Blob { text } }
        root: object(expression: "HEAD:CODEOWNERS") { ... on Blob { text } }
        docs: object(expression: "HEAD:docs/CODEOWNERS") { ... on Blob { text } }
      }
    }
  }
  """
}

func runsQuery(_ ids: [String]) -> String {
  """
  query {
    viewer { login url }
    nodes(ids: \(literal(ids))) {
      ... on Repository {
        id name nameWithOwner url owner { __typename }
        vulnerabilityAlerts(states: OPEN, last: \(buildAlerts)) {
          nodes {
            number createdAt
            securityAdvisory { summary }
            securityVulnerability { severity package { name } }
            dependabotUpdate { error { errorType } pullRequest { state } }
          }
        }
        pullRequests(states: OPEN, first: \(buildPullRequests), orderBy: { field: CREATED_AT, direction: DESC }) {
          nodes {
            id number title url createdAt updatedAt mergeable author { login }
            commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
          }
        }
        defaultBranchRef {
          target {
            ... on Commit {
              history(first: \(buildCommits)) {
                nodes {
                  checkSuites(last: \(buildSuites)) {
                    nodes {
                      status conclusion
                      workflowRun { runNumber createdAt updatedAt displayTitle event url workflow { name } }
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
  }
  """
}

struct ViewerOrgs: Decodable {
  var organizations: Nodes<ViewerOrg>
}

struct ViewerOrg: Decodable {
  var login: String
  var teams: Nodes<TeamSlug>
}

struct TeamSlug: Decodable {
  var slug: String
}

struct TeamRepos: Decodable {
  var pageInfo: Cursor
  var edges: [TeamRepoEdge?]
}

struct Cursor: Decodable {
  var hasNextPage: Bool
  var endCursor: String?
}

struct TeamRepoEdge: Decodable {
  var permission: String
  var node: TeamRepo?
}

struct TeamRepo: Decodable {
  var id: String
  var isArchived: Bool
}

/// Only these let a team own code.
let writePermissions: Set<String> = ["WRITE", "MAINTAIN", "ADMIN"]

struct OwnersNode: Decodable {
  var id: String
  var github: Blob?
  var root: Blob?
  var docs: Blob?

  var codeowners: String? { github?.text ?? root?.text ?? docs?.text }
}

struct Blob: Decodable {
  /// Null for a binary file.
  var text: String?
}

struct RunsRepo: Decodable {
  var id: String
  var name: String
  var nameWithOwner: String
  var url: String?
  var owner: Owner?
  /// Null when the token can't read the repository's alerts.
  var vulnerabilityAlerts: Nodes<AlertNode>?
  var pullRequests: Nodes<OpenPullRequest>?
  var defaultBranchRef: RunsRef?

  var repository: Repository { Repository(name: name, nameWithOwner: nameWithOwner, owner: owner) }
}

struct AlertNode: Decodable {
  var number: Int
  var createdAt: String
  var securityAdvisory: AlertAdvisory?
  var securityVulnerability: AlertVulnerability?
  var dependabotUpdate: DependabotUpdate?
}

struct AlertAdvisory: Decodable {
  var summary: String
}

struct AlertVulnerability: Decodable {
  var severity: String
  var package: Named
}

struct DependabotUpdate: Decodable {
  var error: UpdateError?
  var pullRequest: PullState?
}

struct UpdateError: Decodable {
  var errorType: String
}

struct PullState: Decodable {
  var state: String
}

struct OpenPullRequest: Decodable {
  var id: String
  var number: Int
  var title: String
  var url: String
  var createdAt: String
  var updatedAt: String
  /// `UNKNOWN` until GitHub has computed it.
  var mergeable: String
  /// Null for a deleted account.
  var author: Login?
  var commits: Nodes<CommitNode>?

  /// Null when the head commit has no checks.
  var rollup: String? { commits?.nodes.last??.commit.statusCheckRollup?.state }
}

struct RunsRef: Decodable {
  var target: RunsCommit?
}

struct RunsCommit: Decodable {
  var history: Nodes<HistoryCommit>?
}

struct HistoryCommit: Decodable {
  var checkSuites: Nodes<Suite>
}

struct Suite: Decodable {
  var status: String
  var conclusion: String?
  var workflowRun: RunNode?
}

struct RunNode: Decodable {
  var runNumber: Int
  var createdAt: String
  var updatedAt: String
  var displayTitle: String
  var event: String
  var url: String
  var workflow: Named
}

struct Named: Decodable {
  var name: String
}

/// Dependabot runs share one workflow; "npm_and_yarn in /. for qs - Update
/// #123" is the job, less its update number.
func dependabotTitle(_ title: String) -> String {
  guard let cut = title.range(of: " - Update #", options: .backwards) else { return title }
  return String(title[..<cut.lowerBound])
}

/// Which runs supersede each other: a workflow, or for Dependabot one
/// ecosystem and directory, whichever dependency it updated.
func runKey(_ run: RunNode) -> String {
  guard run.event == "dynamic" else { return run.workflow.name }
  let job = dependabotTitle(run.displayTitle)
  var scope = job.range(of: " for ").map { String(job[..<$0.lowerBound]) } ?? job
  // Group-PR refreshes say "in /", weekly runs "in /.": the same directory.
  if scope.hasSuffix("/.") { scope.removeLast() }
  return "\(run.workflow.name)\n\(scope)"
}

/// Each workflow's newest completed run that counts, kept when it failed.
func brokenRuns(_ repo: RunsRepo) -> [Item] {
  var latest: [String: (conclusion: String, run: RunNode)] = [:]
  let commits = repo.defaultBranchRef?.target?.history?.nodes.compactMap { $0 } ?? []
  for suite in commits.flatMap({ $0.checkSuites.nodes.compactMap { $0 } }) {
    guard let run = suite.workflowRun, suite.status == "COMPLETED", let conclusion = suite.conclusion,
      !ignoredConclusions.contains(conclusion)
    else { continue }
    let key = runKey(run)
    // RFC 3339 UTC timestamps sort lexically.
    if let seen = latest[key], seen.run.createdAt >= run.createdAt { continue }
    latest[key] = (conclusion, run)
  }
  let repository = repo.repository
  return latest.values.filter { brokenConclusions.contains($0.conclusion) }.map { conclusion, run in
    let detail = run.event == "dynamic" ? dependabotTitle(run.displayTitle) : run.displayTitle
    let title = detail == run.workflow.name ? detail : "\(run.workflow.name): \(detail)"
    let event = run.event == "dynamic" ? "automatic" : run.event.replacingOccurrences(of: "_", with: " ")
    let outcome =
      conclusion == "FAILURE" ? "" : ", \(conclusion.lowercased().replacingOccurrences(of: "_", with: " "))"
    return Item(
      id: run.url, number: run.runNumber, title: title, repository: repository, isPullRequest: false,
      isDraft: false, head: nil, review: nil, reviewRoute: nil, url: run.url, updatedAt: run.updatedAt,
      author: "on \(event)\(outcome)", isWorkflowRun: true)
  }
}

/// Why a Dependabot PR is stuck, the most actionable first; nil when it isn't.
/// Dependabot's own runs report success even when its rebase gives up, so
/// only the PR shows these.
func stuckReason(_ pr: OpenPullRequest, now: Date) -> Stuck? {
  if pr.mergeable == "CONFLICTING" { return .conflict }
  if let rollup = pr.rollup, failingRollups.contains(rollup) { return .failingChecks }
  if let opened = date(pr.createdAt), now.timeIntervalSince(opened) >= stuckAge {
    return .stale(days: Int(now.timeIntervalSince(opened) / 86400))
  }
  return nil
}

/// The repository's stuck Dependabot PRs.
func stuckPullRequests(_ repo: RunsRepo, now: Date) -> [Item] {
  let open = repo.pullRequests?.nodes.compactMap { $0 } ?? []
  return open.filter { $0.author?.login == dependabotLogin }.compactMap { pr in
    stuckReason(pr, now: now).map { reason in
      Item(
        id: pr.id, number: pr.number, title: pr.title, repository: repo.repository, isPullRequest: true,
        isDraft: false, head: nil, review: nil, reviewRoute: nil, url: pr.url, updatedAt: pr.updatedAt,
        author: dependabotLogin, stuck: reason)
    }
  }
}

/// Why an open alert has no fix on the way; nil when one is, or may be.
/// Without an error, any open Dependabot PR may be a group that carries the
/// fix, and shows as stuck if it is.
func alertReason(_ alert: AlertNode, dependabotPROpen: Bool, now: Date) -> Alert? {
  let update = alert.dependabotUpdate
  if update?.pullRequest?.state == "OPEN" { return nil }
  if let error = update?.error?.errorType {
    return coveredUpdateErrors.contains(error) ? nil : .updateFailed
  }
  guard !dependabotPROpen, let opened = date(alert.createdAt), now.timeIntervalSince(opened) >= alertGrace
  else { return nil }
  return .noFix
}

/// The repository's open Dependabot alerts that no PR is fixing. A failed
/// security update leaves no PR and its run is superseded by the next weekly
/// run, so only the alert shows it.
func unfixedAlerts(_ repo: RunsRepo, now: Date) -> [Item] {
  guard let base = repo.url else { return [] }
  let dependabotPROpen =
    repo.pullRequests?.nodes.contains { $0?.author?.login == dependabotLogin } ?? false
  return (repo.vulnerabilityAlerts?.nodes.compactMap { $0 } ?? []).compactMap { alert in
    alertReason(alert, dependabotPROpen: dependabotPROpen, now: now).map { reason in
      let package = alert.securityVulnerability?.package.name
      let summary = alert.securityAdvisory?.summary
      let title = [package, summary].compactMap { $0 }.joined(separator: ": ")
      let url = "\(base)/security/dependabot/\(alert.number)"
      let severity = alert.securityVulnerability.map { "\($0.severity.lowercased()) severity" }
      return Item(
        id: url, number: alert.number, title: title.isEmpty ? "Dependabot alert" : title,
        repository: repo.repository, isPullRequest: false, isDraft: false, head: nil, review: nil,
        reviewRoute: nil, url: url, updatedAt: alert.createdAt, author: severity ?? "", alert: reason)
    }
  }
}

/// Splits `items` into runs of at most `size`.
func batches<T>(_ items: [T], _ size: Int) -> [[T]] {
  stride(from: 0, to: items.count, by: size).map { Array(items[$0..<min($0 + size, items.count)]) }
}

extension GitHub {
  /// The Broken builds queue, as a section's page.
  func builds(as credential: Credential) async -> SectionFetch {
    var identity: Identity?
    let ids: [String]
    if let cached = await buildRepos.ids(for: credential) {
      ids = cached
    } else {
      switch await watchedRepos(as: credential) {
      case .success(let (who, found)):
        identity = who
        ids = found
        await buildRepos.store(found, for: credential)
      case .failure(let error):
        return SectionFetch(identity: identity, page: .failure(error), warnings: [])
      }
    }
    let results = await withTaskGroup(of: Result<Answered, GhError>.self) { group in
      for batch in batches(ids, buildRepoBatch) {
        group.addTask { await self.answered(runsQuery(batch), as: credential) }
      }
      return await group.reduce(into: []) { $0.append($1) }
    }
    var items: [Item] = []
    var warnings: [GhError] = []
    var failures: [GhError] = []
    var withheld = 0
    var unreadable = 0
    for result in results {
      switch result {
      case .failure(let error): failures.append(error)
      case .success(let answered):
        identity = identity ?? answered.identity
        guard case .array(let nodes) = answered.data["nodes"] else {
          failures.append(answered.errors.first?.error ?? .parse("no nodes in the response"))
          continue
        }
        for node in nodes {
          if node.isNull {
            withheld += 1
          } else if let repo = try? node.decode(RunsRepo.self) {
            let now = Date()
            items += brokenRuns(repo) + stuckPullRequests(repo, now: now) + unfixedAlerts(repo, now: now)
          } else {
            unreadable += 1
          }
        }
      }
    }
    if !ids.isEmpty && failures.count == results.count {
      return SectionFetch(identity: identity, page: .failure(failures[0]), warnings: [])
    }
    for error in failures where !warnings.contains(error) { warnings.append(error) }
    if withheld > 0 { warnings.append(.withheld(withheld)) }
    if unreadable > 0 { warnings.append(.unreadable(unreadable)) }
    rank(&items, by: .attention)
    let page = Page(items: items, total: items.count, truncated: false, returned: items.count)
    return SectionFetch(identity: identity, page: .success(page), warnings: warnings)
  }

  /// The teams the viewer is on.
  func viewerTeams(as credential: Credential) async -> Result<(Identity, [Team]), GhError> {
    let login: String
    switch await answered(viewerQuery, as: credential) {
    case .success(let a): login = a.identity.login
    case .failure(let error): return .failure(error)
    }
    let answered: Answered
    switch await self.answered(viewerTeamsQuery(login: login), as: credential) {
    case .success(let a): answered = a
    case .failure(let error): return .failure(error)
    }
    guard let orgs = try? answered.data["memberships"]?.decode(ViewerOrgs.self) else {
      return .failure(answered.errors.first?.error ?? .parse("no organizations in the response"))
    }
    let teams = orgs.organizations.nodes.compactMap { $0 }.flatMap { org in
      org.teams.nodes.compactMap { $0.map { Team(org: org.login, slug: $0.slug) } }
    }
    return .success((answered.identity, teams))
  }

  /// The writable, unarchived repositories of the viewer's teams whose
  /// CODEOWNERS gives one of those teams everything. Fails whole, so a
  /// partial list is never kept.
  func watchedRepos(as credential: Credential) async -> Result<(Identity, [String]), GhError> {
    let identity: Identity
    let teams: [Team]
    switch await viewerTeams(as: credential) {
    case .success(let (who, found)): (identity, teams) = (who, found)
    case .failure(let error): return .failure(error)
    }
    let found = await withTaskGroup(of: (Int, Result<[String], GhError>).self) { group in
      for (index, team) in teams.enumerated() {
        group.addTask { (index, await self.writableRepos(of: team, as: credential)) }
      }
      return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
    }
    var candidates: [String] = []
    var seen: Set<String> = []
    for index in teams.indices {
      switch found[index] {
      case .success(let ids)?:
        for id in ids where seen.insert(id).inserted { candidates.append(id) }
      case .failure(let error)?: return .failure(error)
      case nil: return .failure(.cancelled)
      }
    }
    let owners = Set(teams.map(\.handle))
    let lookups = await withTaskGroup(of: Result<Answered, GhError>.self) { group in
      for batch in batches(candidates, ownersBatch) {
        group.addTask { await self.answered(ownersQuery(batch), as: credential) }
      }
      return await group.reduce(into: []) { $0.append($1) }
    }
    var owned: Set<String> = []
    for lookup in lookups {
      let answered: Answered
      switch lookup {
      case .success(let a): answered = a
      case .failure(let error): return .failure(error)
      }
      guard case .array(let nodes) = answered.data["nodes"] else {
        return .failure(answered.errors.first?.error ?? .parse("no nodes in the response"))
      }
      for node in nodes {
        guard let repo = try? node.decode(OwnersNode.self), let text = repo.codeowners else { continue }
        if ownsEverything(text, owners: owners) { owned.insert(repo.id) }
      }
    }
    return .success((identity, candidates.filter(owned.contains)))
  }

  /// A team's writable, unarchived repositories, every page.
  func writableRepos(of team: Team, as credential: Credential) async -> Result<[String], GhError> {
    var ids: [String] = []
    var cursor: String?
    repeat {
      let answered: Answered
      switch await self.answered(teamReposQuery(team, after: cursor), as: credential) {
      case .success(let a): answered = a
      case .failure(let error): return .failure(error)
      }
      let value = (answered.data["organization"] ?? .null)["team"]["repositories"]
      guard !value.isNull, let page = try? value.decode(TeamRepos.self) else {
        let fallback = GhError.github("team \(team.org)/\(team.slug) was not found")
        return .failure(answered.errors.first?.error ?? fallback)
      }
      for edge in page.edges.compactMap({ $0 }) where writePermissions.contains(edge.permission) {
        if let repo = edge.node, !repo.isArchived { ids.append(repo.id) }
      }
      cursor = page.pageInfo.hasNextPage ? page.pageInfo.endCursor : nil
    } while cursor != nil
    return .success(ids)
  }

  private func answered(_ query: String, as credential: Credential) async -> Result<Answered, GhError> {
    switch await graphql(query, as: credential) {
    case .success(let reply): decodeResponse(reply)
    case .failure(let error): .failure(error)
    }
  }
}
