import Foundation
import Testing

@testable import GhInboxCore

private func run(
  _ workflow: String, _ conclusion: String?, at createdAt: String, event: String = "push",
  title: String = "a commit", number: Int = 1, status: String = "COMPLETED"
) -> JSON {
  [
    "status": .string(status), "conclusion": conclusion.map { .string($0) } ?? nil,
    "workflowRun": [
      "runNumber": .int(number), "createdAt": .string(createdAt), "updatedAt": .string(createdAt),
      "displayTitle": .string(title), "event": .string(event),
      "url": .string("https://github.com/o/r/actions/runs/\(workflow)-\(number)"),
      "workflow": ["name": .string(workflow)],
    ],
  ]
}

/// A repository whose default branch's commits, newest first, carry `commits`.
private func repo(_ commits: [[JSON]], name: String = "r") -> JSON {
  [
    "id": .string("R_\(name)"), "name": .string(name), "nameWithOwner": .string("o/\(name)"),
    "owner": ["__typename": "Organization"],
    "defaultBranchRef": [
      "target": ["history": ["nodes": .array(commits.map { ["checkSuites": ["nodes": .array($0)]] })]]
    ],
  ]
}

private func broken(_ json: JSON) throws -> [Item] {
  brokenRuns(try json.decode(RunsRepo.self)).sorted { $0.title < $1.title }
}

private let viewer: JSON = ["login": "me", "url": "https://github.com/me"]

struct BuildsTests {
  @Test func onlyTheLastWholeRepositoryRuleCounts() {
    let owners: Set = [Team(org: "Acme", slug: "Platform").handle, "@acme/web"]
    #expect(owners.contains("@acme/platform"), "handles are lowercased")
    #expect(ownsEverything("* @acme/platform", owners: owners))
    #expect(ownsEverything("* @acme/web", owners: owners), "any of the viewer's teams")
    #expect(ownsEverything("# comment\n*   @someone @Acme/Platform  # trailing", owners: owners))
    #expect(!ownsEverything("/docs/ @acme/platform", owners: owners), "partial owners are left out")
    #expect(!ownsEverything("* @acme/platform\n* @acme/data", owners: owners), "a later rule wins")
    #expect(!ownsEverything("# * @acme/platform", owners: owners))
    #expect(!ownsEverything("* @acme/platform-extra", owners: owners))
  }

  @Test func aWorkflowIsBrokenWhenItsNewestRunThatCountsFailed() throws {
    let found = try broken(
      repo([
        [
          run("Tests", "CANCELLED", at: "2026-11-03T00:00:00Z"),
          run("Lint", "SUCCESS", at: "2026-11-03T00:00:00Z"),
          run("Build", nil, at: "2026-11-03T00:00:00Z", status: "IN_PROGRESS"),
        ],
        [
          run("Tests", "FAILURE", at: "2026-11-02T00:00:00Z", number: 7),
          run("Lint", "FAILURE", at: "2026-11-02T00:00:00Z"),
          run("Build", "TIMED_OUT", at: "2026-11-02T00:00:00Z", number: 3),
        ],
      ]))
    #expect(
      found.map(\.title) == ["Build: a commit", "Tests: a commit"], "a cancel leaves the failure standing")
    #expect(found.map(\.number) == [3, 7])
    #expect(found.allSatisfy { $0.isWorkflowRun && Kind($0) == .workflowRun })
    #expect(found.first?.author == "on push, timed out")
  }

  @Test func aCancelledRunAloneIsNotBroken() throws {
    #expect(try broken(repo([[run("Tests", "CANCELLED", at: "2026-11-03T00:00:00Z")]])).isEmpty)
  }

  /// Each ecosystem and directory is its own job; which dependency it updated isn't.
  @Test func dependabotJobsSupersedeOnlyTheirOwn() throws {
    let found = try broken(
      repo([
        [
          run(
            "Dependabot Updates", "SUCCESS", at: "2026-11-05T00:00:00Z", event: "dynamic",
            title: "cargo in /. for rand - Update #3"),
          run(
            "Dependabot Updates", "FAILURE", at: "2026-11-04T00:00:00Z", event: "dynamic",
            title: "cargo in /. for tokio - Update #2"),
          run(
            "Dependabot Updates", "FAILURE", at: "2026-11-04T00:00:00Z", event: "dynamic",
            title: "npm_and_yarn in /web - Update #1"),
        ]
      ]))
    #expect(found.map(\.title) == ["Dependabot Updates: npm_and_yarn in /web"])
    #expect(found.first?.author == "on automatic")
  }

  /// A group PR's refresh job says "in /"; the weekly job says "in /.".
  @Test func aWeeklySuccessClearsAFailedGroupRefresh() throws {
    let found = try broken(
      repo([
        [
          run(
            "Dependabot Updates", "SUCCESS", at: "2026-11-14T22:21:00Z", event: "dynamic",
            title: "cargo in /. - Update #2")
        ],
        [
          run(
            "Dependabot Updates", "FAILURE", at: "2026-11-14T00:03:00Z", event: "dynamic",
            title: "cargo in / for aws-sdk-s3, tokio - Update #1")
        ],
      ]))
    #expect(found.isEmpty)
  }

  /// Dependabot's runs succeed while its PR sits stuck, so only the PR shows it.
  @Test func aDependabotPRIsStuckWhenConflictedFailingOrOld() throws {
    let now = try #require(date("2026-11-22T12:00:00Z"))
    let pull = { (number: Int, login: String?, mergeable: String, rollup: String?, opened: String) -> JSON in
      [
        "id": .string("PR_\(number)"), "number": .int(number), "title": .string("Bump \(number)"),
        "url": .string("https://github.com/o/r/pull/\(number)"), "createdAt": .string(opened),
        "updatedAt": "2026-11-17T01:33:37Z", "mergeable": .string(mergeable),
        "author": login.map { ["login": .string($0)] } ?? nil,
        "commits": [
          "nodes": [["commit": ["statusCheckRollup": rollup.map { ["state": .string($0)] } ?? nil]]]
        ],
      ]
    }
    let fresh = "2026-11-20T00:00:00Z"
    var json = repo([])
    json["pullRequests"] = [
      "nodes": [
        pull(19, "dependabot", "CONFLICTING", "SUCCESS", fresh),
        pull(20, "dependabot", "MERGEABLE", "FAILURE", fresh),
        pull(21, "dependabot", "MERGEABLE", "ERROR", fresh),
        pull(22, "dependabot", "MERGEABLE", "SUCCESS", "2026-09-29T01:35:40Z"),
        pull(23, "dependabot", "MERGEABLE", "SUCCESS", fresh),
        pull(24, "dependabot", "UNKNOWN", "PENDING", fresh),
        pull(25, "dependabot", "MERGEABLE", nil, "2026-11-08T12:00:01Z"),
        pull(26, "someone", "CONFLICTING", "FAILURE", "2026-01-01T00:00:00Z"),
        pull(27, nil, "CONFLICTING", "FAILURE", "2026-01-01T00:00:00Z"),
      ]
    ]
    let found = stuckPullRequests(try json.decode(RunsRepo.self), now: now)
    #expect(found.map(\.number) == [19, 20, 21, 22])
    #expect(
      found.map(\.stuck) == [.conflict, .failingChecks, .failingChecks, .stale(days: 54)],
      "a conflict outranks age; a PR just short of 14 days is not stuck")
    #expect(found.first?.url == "https://github.com/o/r/pull/19")
    #expect(found.allSatisfy { $0.isPullRequest && Kind($0) == .stuck($0.stuck!) })
    #expect(
      found.map { Kind($0).badge } == ["Merge conflict", "Checks failing", "Checks failing", "Open 54 days"])
  }

  @Test func aRepositoryWithoutPullRequestsHasNoneStuck() throws {
    #expect(stuckPullRequests(try repo([]).decode(RunsRepo.self), now: Date()).isEmpty)
  }

  /// A failed security update opens no PR, and the next weekly run hides its
  /// failure, so only the alert shows it.
  @Test func anAlertIsUnfixedWhenNoPRCarriesItsFix() throws {
    let now = try #require(date("2026-11-29T12:00:00Z"))
    let alert = { (number: Int, error: String?, pr: String?, opened: String) -> JSON in
      [
        "number": .int(number), "createdAt": .string(opened),
        "securityAdvisory": ["summary": "lexical-core has multiple soundness issues"],
        "securityVulnerability": ["severity": "LOW", "package": ["name": "lexical-core"]],
        "dependabotUpdate": [
          "error": error.map { ["errorType": .string($0)] } ?? nil,
          "pullRequest": pr.map { ["state": .string($0)] } ?? nil,
        ],
      ]
    }
    let old = "2026-11-04T22:56:36Z"
    var json = repo([])
    json["url"] = "https://github.com/o/r"
    json["vulnerabilityAlerts"] = [
      "nodes": [
        alert(1, "security_update_not_possible", nil, old),
        alert(2, nil, nil, old),
        alert(3, nil, "OPEN", old),
        alert(4, "pull_request_exists_for_security_update", nil, old),
        alert(5, nil, "CLOSED", old),
        alert(6, nil, nil, "2026-11-29T00:00:00Z"),
        alert(7, "security_update_not_possible", "OPEN", old),
      ]
    ]
    let found = unfixedAlerts(try json.decode(RunsRepo.self), now: now)
    #expect(found.map(\.number) == [1, 2, 5], "an open or reported PR covers it; a new alert gets a day")
    #expect(found.map(\.alert) == [.updateFailed, .noFix, .noFix])
    #expect(found.first?.title == "lexical-core: lexical-core has multiple soundness issues")
    #expect(found.first?.url == "https://github.com/o/r/security/dependabot/1")
    #expect(found.first?.author == "low severity")
    #expect(found.allSatisfy { !$0.isPullRequest && Kind($0) == .alert($0.alert!) })
    #expect(found.map { Kind($0).badge } == ["Update failed", "No fix PR", "No fix PR"])

    // Any open Dependabot PR may be a group carrying the fix; a failed update
    // still shows.
    json["pullRequests"] = [
      "nodes": [
        [
          "id": "PR_9", "number": 9, "title": "Bump the all-dependencies group",
          "url": "https://github.com/o/r/pull/9", "createdAt": "2026-11-28T00:00:00Z",
          "updatedAt": "2026-11-28T00:00:00Z", "mergeable": "MERGEABLE", "author": ["login": "dependabot"],
        ]
      ]
    ]
    #expect(unfixedAlerts(try json.decode(RunsRepo.self), now: now).map(\.number) == [1])
  }

  @Test func alertsTheTokenCannotReadAreLeftOut() throws {
    var json = repo([])
    json["url"] = "https://github.com/o/r"
    json["vulnerabilityAlerts"] = nil
    #expect(unfixedAlerts(try json.decode(RunsRepo.self), now: Date()).isEmpty)
  }

  @Test func repositoriesComeFromTheViewersTeamsAndTheirCodeowners() async throws {
    let server = FakeGitHub { request in
      if request.query.contains("userLogins:") {
        #expect(request.query.contains(#"userLogins: ["me"]"#), "teams the viewer is on")
        let orgs: JSON = [
          "nodes": [
            ["login": "acme", "teams": ["nodes": [["slug": "platform"], ["slug": "web"]]]],
            ["login": "other", "teams": ["nodes": []]],
          ]
        ]
        return .json(["data": ["viewer": viewer, "memberships": ["organizations": orgs]]])
      }
      if request.query.contains("team(slug: \"web\")") {
        let repos: JSON = [
          "pageInfo": ["hasNextPage": false, "endCursor": nil],
          "edges": [
            ["permission": "WRITE", "node": ["id": "R_owned", "isArchived": false]],
            ["permission": "ADMIN", "node": ["id": "R_web", "isArchived": false]],
          ],
        ]
        return .json(["data": ["viewer": viewer, "organization": ["team": ["repositories": repos]]]])
      }
      if request.query.contains("team(slug: \"platform\")") {
        let edge = { (id: String, permission: String, archived: Bool) -> JSON in
          ["permission": .string(permission), "node": ["id": .string(id), "isArchived": .bool(archived)]]
        }
        let repos: JSON = [
          "pageInfo": ["hasNextPage": false, "endCursor": nil],
          "edges": [
            edge("R_owned", "WRITE", false), edge("R_partial", "WRITE", false), edge("R_read", "READ", false),
            edge("R_old", "ADMIN", true),
          ],
        ]
        return .json(["data": ["viewer": viewer, "organization": ["team": ["repositories": repos]]]])
      }
      if request.query.contains("CODEOWNERS") {
        #expect(
          request.query.contains(#"["R_owned","R_partial","R_web"]"#),
          "read-only and archived are skipped, and a repository two teams share is read once")
        let nodes: JSON = [
          ["id": "R_owned", "github": nil, "root": ["text": "* @acme/platform"], "docs": nil],
          ["id": "R_partial", "github": ["text": "/src/ @acme/platform"], "root": nil, "docs": nil],
          ["id": "R_web", "github": ["text": "* @acme/web"], "root": nil, "docs": nil],
        ]
        return .json(["data": ["viewer": viewer, "nodes": nodes]])
      }
      if !request.query.contains("checkSuites") { return .json(["data": ["viewer": viewer]]) }
      #expect(request.query.contains(#"nodes(ids: ["R_owned","R_web"])"#))
      let failing = repo([[run("Tests", "FAILURE", at: "2026-11-02T00:00:00Z")]], name: "owned")
      return .json(["data": ["viewer": viewer, "nodes": [failing, repo([], name: "web")]]])
    }
    let github = server.github()
    let fetch = await github.builds(as: server.credential)
    #expect(fetch.identity?.login == "me")
    let page = try #require(fetch.page.success)
    #expect(page.items.map(\.repository.nameWithOwner) == ["o/owned"])
    #expect(fetch.warnings.isEmpty)

    // The repository list is kept; only the runs are asked for again.
    let before = server.received.count
    _ = await github.builds(as: server.credential)
    #expect(server.received.count == before + 1)
  }

  @Test func anUnreadableTeamListFails() async {
    let server = responding([
      "data": ["viewer": viewer, "memberships": nil],
      "errors": [["type": "FORBIDDEN", "message": "Resource not accessible"]],
    ])
    let fetch = await server.github().builds(as: server.credential)
    #expect(kind(fetch.page.failure) == "forbidden")
  }

  @Test func noTeamsWatchNothing() async throws {
    let server = responding([
      "data": ["viewer": viewer, "memberships": ["organizations": ["nodes": []]]]
    ])
    let fetch = await server.github().builds(as: server.credential)
    #expect(try #require(fetch.page.success).items.isEmpty)
  }

  @Test func theQueueLinksToTheViewersOrganizations() {
    let builds = sections.firstIndex { $0.source == .builds }!
    #expect(searchURL(builds, host: "github.com") == "https://github.com/settings/organizations")
  }
}
