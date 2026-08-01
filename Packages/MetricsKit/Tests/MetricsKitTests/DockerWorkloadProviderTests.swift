import Darwin
import Foundation
import XCTest
@testable import MetricsKit

final class DockerWorkloadProviderTests: XCTestCase {
    func testFixtureCollectsDockerWorkloadWithoutFabricatingUnsupportedFields() throws {
        let transport = FixtureDockerTransport(responses: fixtureResponses)
        let capturedAt = Date(timeIntervalSince1970: 2_000_000_000)
        let provider = DockerWorkloadProvider(
            transport: transport,
            configuration: DockerWorkloadProviderConfiguration(
                requestTimeout: 0.5,
                cycleTimeout: 2,
                maximumResponseBytes: 128 * 1_024,
                maximumRequestsPerCycle: 10,
                maximumMetadataRequestsPerCycle: 4,
                maximumStatisticsRequestsPerCycle: 4
            ),
            now: { capturedAt }
        )

        let snapshot = provider.fetchSnapshot()

        XCTAssertEqual(snapshot.availability, .available)
        XCTAssertEqual(snapshot.capturedAt, capturedAt)
        XCTAssertEqual(snapshot.engine?.name, "Docker Desktop")
        XCTAssertEqual(snapshot.engine?.version, "27.1.1")
        XCTAssertEqual(snapshot.engine?.apiVersion, "1.46")
        XCTAssertEqual(snapshot.runningCount, 1)
        XCTAssertEqual(snapshot.issueCount, 1)
        XCTAssertFalse(snapshot.detailsArePartial)

        let workload = try XCTUnwrap(snapshot.workloads.first)
        XCTAssertEqual(workload.id, "abc123")
        XCTAssertEqual(workload.name, "web")
        XCTAssertEqual(workload.state, .running)
        XCTAssertEqual(workload.health, .unhealthy)
        XCTAssertEqual(
            try XCTUnwrap(workload.cpuPercent),
            200,
            accuracy: 0.001
        )
        XCTAssertEqual(workload.memoryUsageBytes, 400_000_000)
        XCTAssertEqual(workload.memoryLimitBytes, 1_000_000_000)
        XCTAssertEqual(workload.statisticsCapturedAt, capturedAt)
        XCTAssertEqual(workload.restartCount, 3)
        XCTAssertEqual(workload.recentRestartCount, 0)
        XCTAssertEqual(workload.image.reference, "example/web:latest")
        XCTAssertEqual(workload.image.repositoryTags, ["example/web:latest"])
        XCTAssertEqual(
            workload.image.createdAt,
            Date(timeIntervalSince1970: 1_700_000_000)
        )
        XCTAssertEqual(workload.project?.name, "sample")
        XCTAssertEqual(workload.project?.service, "web")
        XCTAssertEqual(
            workload.project?.configurationFiles,
            ["/missing/compose.yml", "/missing/compose.dev.yml"]
        )
        XCTAssertEqual(
            workload.repositoryRoute?.directoryURL.path,
            "/missing/project"
        )
        XCTAssertEqual(workload.ports, [
            WorkloadPort(
                privatePort: 80,
                publicPort: 8_080,
                hostAddress: "127.0.0.1",
                transport: "tcp"
            ),
            WorkloadPort(privatePort: 443, transport: "tcp")
        ])
        XCTAssertEqual(workload.volumes.count, 1)
        XCTAssertEqual(workload.volumes.first?.name, "sample_data")
        XCTAssertNil(workload.volumes.first?.currentSizeBytes)
        XCTAssertNil(workload.volumes.first?.growthBytesPerSecond)
        XCTAssertEqual(
            transport.requestedPaths,
            [
                "/version",
                "/containers/json?all=1",
                "/images/json?all=0",
                "/containers/abc123/json",
                "/containers/abc123/stats?stream=false&one-shot=true"
            ]
        )
        XCTAssertTrue(
            transport.requests.allSatisfy {
                $0.timeout <= 0.5 && $0.maximumResponseBytes <= 128 * 1_024
            }
        )
        XCTAssertEqual(
            transport.requests.first?.maximumResponseBytes,
            64 * 1_024
        )
    }

    func testUnavailableEngineAndInaccessibleSocketRemainDistinct() {
        XCTAssertEqual(
            failedSnapshot(.socketNotFound).availability,
            .engineUnavailable
        )
        XCTAssertEqual(
            failedSnapshot(.connectionFailed).availability,
            .engineUnavailable
        )
        XCTAssertEqual(
            failedSnapshot(.socketInaccessible).availability,
            .socketInaccessible
        )
        XCTAssertEqual(failedSnapshot(.timedOut).availability, .timedOut)
        XCTAssertEqual(
            failedSnapshot(.responseTooLarge).availability,
            .responseTooLarge
        )
        XCTAssertEqual(
            failedSnapshot(.malformedResponse).availability,
            .invalidResponse
        )
    }

    func testFailedMetricSampleIsNilRatherThanZero() {
        let provider = DockerWorkloadProvider(
            transport: FixtureDockerTransport(error: .socketNotFound)
        )

        XCTAssertNil(provider.sample())
        XCTAssertEqual(provider.latestSnapshot?.availability, .engineUnavailable)
        XCTAssertEqual(provider.latestSnapshot?.workloads, [])
    }

    func testSuccessfulEmptyEngineProducesAnAccurateZeroCount() throws {
        let responses: [String: String] = [
            "/version": #"{"Platform":{"Name":"Docker"},"Version":"27","ApiVersion":"1.46"}"#,
            "/containers/json?all=1": "[]",
            "/images/json?all=0": "[]"
        ]
        let provider = DockerWorkloadProvider(
            transport: FixtureDockerTransport(responses: responses)
        )

        let sample = try XCTUnwrap(provider.sample())
        XCTAssertEqual(sample.unit, .count)
        XCTAssertEqual(sample.value, 0)
        XCTAssertEqual(sample.detail["total"], 0)
        XCTAssertEqual(provider.latestSnapshot?.availability, .available)
    }

    func testEnrichmentLimitsKeepBasicRecordsAndMarkDetailsPartial() {
        let containers = """
        [
          {"Id":"first","Names":["/first"],"Image":"one:latest","ImageID":"sha256:one","Created":1,"State":"running","Status":"Up","Ports":[],"Labels":{}},
          {"Id":"second","Names":["/second"],"Image":"two:latest","ImageID":"sha256:two","Created":2,"State":"running","Status":"Up","Ports":[],"Labels":{}}
        ]
        """
        let transport = FixtureDockerTransport(responses: [
            "/version": #"{"Platform":{"Name":"Docker"},"Version":"27","ApiVersion":"1.46"}"#,
            "/containers/json?all=1": containers,
            "/images/json?all=0": "[]",
            "/containers/first/json": #"{"State":{"Status":"running"},"RestartCount":0,"Config":{"Labels":{},"ExposedPorts":{}},"NetworkSettings":{"Ports":{}},"Mounts":[]}"#,
            "/containers/first/stats?stream=false&one-shot=true": Self.statsFixture
        ])
        let provider = DockerWorkloadProvider(
            transport: transport,
            configuration: DockerWorkloadProviderConfiguration(
                maximumMetadataRequestsPerCycle: 1,
                maximumStatisticsRequestsPerCycle: 1
            )
        )

        let snapshot = provider.fetchSnapshot()

        XCTAssertEqual(snapshot.workloads.count, 2)
        XCTAssertTrue(snapshot.detailsArePartial)
        XCTAssertFalse(transport.requestedPaths.contains("/containers/second/json"))
        XCTAssertFalse(
            transport.requestedPaths.contains(
                "/containers/second/stats?stream=false&one-shot=true"
            )
        )
        XCTAssertEqual(snapshot.workloads.first?.health, .notConfigured)
        XCTAssertNil(snapshot.workloads.first { $0.id == "second" }?.restartCount)
    }

    func testFailedImageRefreshBacksOffInsteadOfStarvingEveryCycle() {
        let list = """
        [{"Id":"app","Names":["/app"],"Image":"app:latest","ImageID":"sha256:missing","Created":1,"State":"exited","Status":"Exited","Ports":[],"Labels":{}}]
        """
        let transport = FixtureDockerTransport(responses: [
            "/version": Self.versionFixture,
            "/containers/json?all=1": list
        ])
        let provider = DockerWorkloadProvider(
            transport: transport,
            configuration: DockerWorkloadProviderConfiguration(
                maximumMetadataRequestsPerCycle: 0,
                maximumStatisticsRequestsPerCycle: 0
            ),
            now: { Date(timeIntervalSince1970: 2_000_000_000) }
        )

        let first = provider.fetchSnapshot()
        let second = provider.fetchSnapshot()

        XCTAssertTrue(first.detailsArePartial)
        XCTAssertTrue(second.detailsArePartial)
        XCTAssertEqual(
            transport.requestedPaths.filter { $0 == "/images/json?all=0" }.count,
            1
        )
    }

    func testInspectCacheEvictionKeepsDetailsMarkedPartial() {
        let ids = (0..<65).map { String(format: "container%02d", $0) }
        let list = "[" + ids.map {
            "{\"Id\":\"\($0)\",\"Names\":[\"/\($0)\"],\"Image\":\"app:latest\",\"Created\":1,\"State\":\"exited\",\"Status\":\"Exited\",\"Ports\":[],\"Labels\":{}}"
        }.joined(separator: ",") + "]"
        var responses: [String: String] = [
            "/version": Self.versionFixture,
            "/containers/json?all=1": list
        ]
        for id in ids {
            responses["/containers/\(id)/json"] =
                #"{"State":{"Status":"exited"},"RestartCount":0,"Config":{"Labels":{},"ExposedPorts":{}},"NetworkSettings":{"Ports":{}},"Mounts":[]}"#
        }
        let provider = DockerWorkloadProvider(
            transport: FixtureDockerTransport(responses: responses),
            configuration: DockerWorkloadProviderConfiguration(
                maximumRequestsPerCycle: 32,
                maximumMetadataRequestsPerCycle: 16,
                maximumStatisticsRequestsPerCycle: 0
            ),
            now: { Date(timeIntervalSince1970: 2_000_000_000) }
        )

        var snapshot = provider.fetchSnapshot()
        for _ in 0..<4 {
            snapshot = provider.fetchSnapshot()
        }

        XCTAssertEqual(snapshot.workloads.count, 65)
        XCTAssertEqual(
            snapshot.workloads.compactMap(\.restartCount).count,
            64
        )
        XCTAssertTrue(snapshot.detailsArePartial)
    }

    func testNestedMetadataCollectionsAndStringsAreBounded() {
        let labels = (0...256).map { "\"key\($0)\":\"value\"" }
            .joined(separator: ",")
        let oversizedValue = String(repeating: "x", count: 4_097)
        let lists = [
            "[{\"Id\":\"app\",\"Names\":[\"/app\"],\"Image\":\"app:latest\",\"Created\":1,\"Labels\":{\(labels)}}]",
            "[{\"Id\":\"app\",\"Names\":[\"/app\"],\"Image\":\"\(oversizedValue)\",\"Created\":1,\"Labels\":{}}]"
        ]

        for list in lists {
            let provider = DockerWorkloadProvider(
                transport: FixtureDockerTransport(responses: [
                    "/version": Self.versionFixture,
                    "/containers/json?all=1": list
                ])
            )

            let snapshot = provider.fetchSnapshot()
            XCTAssertEqual(snapshot.availability, .available)
            XCTAssertEqual(snapshot.totalCount, 1)
            XCTAssertTrue(snapshot.workloads.isEmpty)
            XCTAssertTrue(snapshot.detailsArePartial)
        }
    }

    func testRepositoryRouteAcceptsOnlyNormalizedAbsolutePaths() {
        let labels = [
            "com.docker.compose.project.working_dir": "/Users/example/project"
        ]
        XCTAssertEqual(
            DockerWorkloadProvider.repositoryPath(labels: labels),
            "/Users/example/project"
        )
        XCTAssertNil(DockerWorkloadProvider.repositoryPath(
            labels: ["com.docker.compose.project.working_dir": "relative/project"]
        ))
        XCTAssertNil(DockerWorkloadProvider.repositoryPath(
            labels: ["com.docker.compose.project.working_dir": "/"]
        ))
        XCTAssertNil(DockerWorkloadProvider.repositoryPath(
            labels: ["com.docker.compose.project.working_dir": "/tmp/bad\npath"]
        ))
    }

    func testSocketResolutionNeverUsesTCPDockerHost() {
        XCTAssertEqual(
            DockerWorkloadProvider.defaultSocketPath(
                environment: ["DOCKER_HOST": "tcp://example.com:2375"],
                homeDirectory: "/Users/test",
                fileExists: { _ in false }
            ),
            "/Users/test/.docker/run/docker.sock"
        )
        XCTAssertEqual(
            DockerWorkloadProvider.defaultSocketPath(
                environment: ["DOCKER_HOST": "unix:///tmp/docker.sock"],
                homeDirectory: "/Users/test",
                fileExists: { _ in false }
            ),
            "/tmp/docker.sock"
        )
    }

    func testConfigurationClampsUnsafeResourceBudgets() {
        let configuration = DockerWorkloadProviderConfiguration(
            requestTimeout: .infinity,
            cycleTimeout: 1_000,
            maximumResponseBytes: .max,
            maximumRequestsPerCycle: .max,
            maximumListedWorkloads: .max,
            maximumMetadataRequestsPerCycle: .max,
            maximumStatisticsRequestsPerCycle: .max,
            metadataMaximumAge: 0,
            statisticsMaximumAge: 0
        )

        XCTAssertEqual(configuration.requestTimeout, 2)
        XCTAssertEqual(configuration.cycleTimeout, 10)
        XCTAssertEqual(configuration.maximumResponseBytes, 2 * 1_024 * 1_024)
        XCTAssertEqual(configuration.maximumRequestsPerCycle, 32)
        XCTAssertEqual(configuration.maximumListedWorkloads, 1_024)
        XCTAssertEqual(configuration.maximumMetadataRequestsPerCycle, 16)
        XCTAssertEqual(configuration.maximumStatisticsRequestsPerCycle, 16)
        XCTAssertEqual(configuration.metadataMaximumAge, 30)
        XCTAssertEqual(configuration.statisticsMaximumAge, 1)
    }

    func testOneShotCPUUsesCountersFromThePreviousCycle() throws {
        let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
        let list = """
        [{"Id":"app","Names":["/app"],"Image":"app:latest","Created":1,"State":"running","Status":"Up","Ports":[],"Labels":{}}]
        """
        let transport = SequenceFixtureDockerTransport(responses: [
            "/version": [Self.versionFixture],
            "/containers/json?all=1": [list],
            "/containers/app/stats?stream=false&one-shot=true": [
                Self.oneShotStatsFixture(total: 1_000, system: 10_000, cpuCount: 2),
                Self.oneShotStatsFixture(total: 1_500, system: 11_000, cpuCount: 2),
                Self.oneShotStatsFixture(total: 2_000, system: 12_000, cpuCount: 2)
            ]
        ])
        let provider = DockerWorkloadProvider(
            transport: transport,
            configuration: DockerWorkloadProviderConfiguration(
                maximumMetadataRequestsPerCycle: 0,
                maximumStatisticsRequestsPerCycle: 1
            ),
            now: { clock.value }
        )

        let first = try XCTUnwrap(provider.fetchSnapshot().workloads.first)
        clock.advance(by: 2)
        let second = try XCTUnwrap(provider.fetchSnapshot().workloads.first)

        XCTAssertNil(first.cpuPercent)
        XCTAssertEqual(try XCTUnwrap(second.cpuPercent), 100, accuracy: 0.001)
        XCTAssertEqual(second.statisticsCapturedAt, clock.value)

        clock.advance(by: 31)
        let afterGap = try XCTUnwrap(provider.fetchSnapshot().workloads.first)
        XCTAssertNil(afterGap.cpuPercent)
    }

    func testStatisticsBudgetRotatesAcrossRunningWorkloads() {
        let list = """
        [
          {"Id":"a","Names":["/a"],"Image":"a:latest","Created":1,"State":"running","Status":"Up","Ports":[],"Labels":{}},
          {"Id":"b","Names":["/b"],"Image":"b:latest","Created":1,"State":"running","Status":"Up","Ports":[],"Labels":{}},
          {"Id":"c","Names":["/c"],"Image":"c:latest","Created":1,"State":"running","Status":"Up","Ports":[],"Labels":{}}
        ]
        """
        let stats = Self.oneShotStatsFixture(
            total: 1_000,
            system: 10_000,
            cpuCount: 2
        )
        let transport = SequenceFixtureDockerTransport(responses: [
            "/version": [Self.versionFixture],
            "/containers/json?all=1": [list],
            "/containers/a/stats?stream=false&one-shot=true": [stats],
            "/containers/b/stats?stream=false&one-shot=true": [stats],
            "/containers/c/stats?stream=false&one-shot=true": [stats]
        ])
        let provider = DockerWorkloadProvider(
            transport: transport,
            configuration: DockerWorkloadProviderConfiguration(
                maximumMetadataRequestsPerCycle: 0,
                maximumStatisticsRequestsPerCycle: 1
            )
        )

        _ = provider.fetchSnapshot()
        _ = provider.fetchSnapshot()
        _ = provider.fetchSnapshot()

        XCTAssertEqual(
            transport.requestedPaths.filter { $0.contains("/stats?") },
            [
                "/containers/a/stats?stream=false&one-shot=true",
                "/containers/b/stats?stream=false&one-shot=true",
                "/containers/c/stats?stream=false&one-shot=true"
            ]
        )
    }

    func testFiveObservedRestartsWithinTenMinutesBecomeAnIssue() throws {
        let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
        let list = """
        [{"Id":"app","Names":["/app"],"Image":"app:latest","Created":1,"State":"running","Status":"Up","Ports":[],"Labels":{}}]
        """
        let inspect: (UInt64) -> String = { count in
            """
            {"State":{"Status":"running"},"RestartCount":\(count),"Config":{"Labels":{},"ExposedPorts":{}},"NetworkSettings":{"Ports":{}},"Mounts":[]}
            """
        }
        let transport = SequenceFixtureDockerTransport(responses: [
            "/version": [Self.versionFixture],
            "/containers/json?all=1": [list],
            "/containers/app/json": [inspect(0), inspect(5)]
        ])
        let provider = DockerWorkloadProvider(
            transport: transport,
            configuration: DockerWorkloadProviderConfiguration(
                maximumMetadataRequestsPerCycle: 1,
                maximumStatisticsRequestsPerCycle: 0,
                metadataRefreshInterval: 1
            ),
            now: { clock.value }
        )

        let baseline = try XCTUnwrap(provider.fetchSnapshot().workloads.first)
        clock.advance(by: 2)
        let restarted = try XCTUnwrap(provider.fetchSnapshot().workloads.first)

        XCTAssertEqual(baseline.recentRestartCount, 0)
        XCTAssertFalse(baseline.hasOperationalIssue)
        XCTAssertEqual(restarted.recentRestartCount, 5)
        XCTAssertTrue(restarted.hasOperationalIssue)
    }

    func testRestartBaselinesExpireAfterClockRollbackOrAProlongedGap() throws {
        let list = """
        [
          {"Id":"a","Names":["/a"],"Image":"a:latest","Created":1,"State":"running","Status":"Up","Ports":[],"Labels":{}},
          {"Id":"b","Names":["/b"],"Image":"b:latest","Created":1,"State":"running","Status":"Up","Ports":[],"Labels":{}}
        ]
        """
        let inspect =
            #"{"State":{"Status":"running"},"RestartCount":0,"Config":{"Labels":{},"ExposedPorts":{}},"NetworkSettings":{"Ports":{}},"Mounts":[]}"#

        for elapsed in [-60.0, 601.0] {
            let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
            let provider = DockerWorkloadProvider(
                transport: FixtureDockerTransport(responses: [
                    "/version": Self.versionFixture,
                    "/containers/json?all=1": list,
                    "/containers/a/json": inspect,
                    "/containers/b/json": inspect
                ]),
                configuration: DockerWorkloadProviderConfiguration(
                    maximumMetadataRequestsPerCycle: 1,
                    maximumStatisticsRequestsPerCycle: 0,
                    metadataRefreshInterval: 1
                ),
                now: { clock.value }
            )

            let baseline = try XCTUnwrap(
                provider.fetchSnapshot().workloads.first { $0.id == "a" }
            )
            XCTAssertEqual(baseline.recentRestartCount, 0)
            clock.advance(by: elapsed)
            let afterGap = try XCTUnwrap(
                provider.fetchSnapshot().workloads.first { $0.id == "a" }
            )

            XCTAssertNil(afterGap.recentRestartCount)
        }
    }

    func testStoppedContainerDoesNotRetainAnUnhealthyIssue() throws {
        let list = """
        [{"Id":"app","Names":["/app"],"Image":"app:latest","Created":1,"State":"exited","Status":"Exited (1) (unhealthy)","Ports":[],"Labels":{}}]
        """
        let inspect = """
        {"State":{"Status":"exited","Health":{"Status":"unhealthy"}},"RestartCount":1,"Config":{"Labels":{},"ExposedPorts":{}},"NetworkSettings":{"Ports":{}},"Mounts":[]}
        """
        let provider = DockerWorkloadProvider(
            transport: SequenceFixtureDockerTransport(responses: [
                "/version": [Self.versionFixture],
                "/containers/json?all=1": [list],
                "/containers/app/json": [inspect]
            ]),
            configuration: DockerWorkloadProviderConfiguration(
                maximumMetadataRequestsPerCycle: 1,
                maximumStatisticsRequestsPerCycle: 0
            )
        )

        let snapshot = provider.fetchSnapshot()
        let workload = try XCTUnwrap(snapshot.workloads.first)

        XCTAssertNil(workload.health)
        XCTAssertFalse(workload.hasOperationalIssue)
        XCTAssertEqual(snapshot.issueCount, 0)
    }

    func testMissingInspectStateDoesNotClaimHealthIsNotConfigured() throws {
        let list = """
        [{"Id":"app","Names":["/app"],"Image":"app:latest","Created":1,"State":"running","Status":"Up","Ports":[],"Labels":{}}]
        """
        let inspect =
            #"{"RestartCount":0,"Config":{"Labels":{},"ExposedPorts":{}},"NetworkSettings":{"Ports":{}},"Mounts":[]}"#
        let provider = DockerWorkloadProvider(
            transport: FixtureDockerTransport(responses: [
                "/version": Self.versionFixture,
                "/containers/json?all=1": list,
                "/containers/app/json": inspect
            ]),
            configuration: DockerWorkloadProviderConfiguration(
                maximumMetadataRequestsPerCycle: 1,
                maximumStatisticsRequestsPerCycle: 0
            )
        )

        let workload = try XCTUnwrap(provider.fetchSnapshot().workloads.first)

        XCTAssertNil(workload.health)
    }

    func testListedWorkloadCapMarksDetailsPartial() {
        let list = """
        [
          {"Id":"a","Names":["/a"],"Image":"a:latest","Created":1,"State":"running","Status":"Up","Ports":[],"Labels":{}},
          {"Id":"b","Names":["/b"],"Image":"b:latest","Created":1,"State":"running","Status":"Up (unhealthy)","Ports":[],"Labels":{}}
        ]
        """
        let provider = DockerWorkloadProvider(
            transport: SequenceFixtureDockerTransport(responses: [
                "/version": [Self.versionFixture],
                "/containers/json?all=1": [list]
            ]),
            configuration: DockerWorkloadProviderConfiguration(
                maximumListedWorkloads: 1,
                maximumMetadataRequestsPerCycle: 0,
                maximumStatisticsRequestsPerCycle: 0
            )
        )

        let snapshot = provider.fetchSnapshot()

        XCTAssertEqual(snapshot.workloads.map(\.id), ["a"])
        XCTAssertEqual(snapshot.totalCount, 2)
        XCTAssertEqual(snapshot.runningCount, 2)
        XCTAssertEqual(snapshot.issueCount, 1)
        XCTAssertTrue(snapshot.detailsArePartial)
    }

    func testInvalidOrDuplicateContainerIDsRejectTheList() {
        let oversizedID = String(repeating: "a", count: 129)
        let lists = [
            """
            [
              {"Id":"same","Names":[],"Image":"a","Created":1},
              {"Id":"same","Names":[],"Image":"b","Created":1}
            ]
            """,
            """
            [{"Id":"\(oversizedID)","Names":[],"Image":"a","Created":1}]
            """,
            #"[{"Id":"bad/id","Names":[],"Image":"a","Created":1}]"#
        ]

        for list in lists {
            let provider = DockerWorkloadProvider(
                transport: SequenceFixtureDockerTransport(responses: [
                    "/version": [Self.versionFixture],
                    "/containers/json?all=1": [list]
                ])
            )

            XCTAssertEqual(provider.fetchSnapshot().availability, .invalidResponse)
        }
    }

    func testTransportRejectsAnOversizedRequestTargetBeforeConnecting() {
        let transport = DockerUnixSocketTransport(socketPath: "/missing/socket")
        XCTAssertThrowsError(try transport.execute(DockerAPIRequest(
            path: "/" + String(repeating: "a", count: 4_096),
            timeout: 1,
            maximumResponseBytes: 1_024
        ))) { error in
            XCTAssertEqual(error as? DockerTransportError, .invalidRequest)
        }
    }

    func testUnixHTTPParserHandlesContentLengthAndChunking() throws {
        let fixed = try DockerUnixSocketTransport.parseResponse(
            Data("HTTP/1.1 200 OK\r\nContent-Length: 7\r\n\r\n{\"x\":1}".utf8),
            maximumBodyBytes: 64
        )
        XCTAssertEqual(fixed.statusCode, 200)
        XCTAssertEqual(String(decoding: fixed.body, as: UTF8.self), "{\"x\":1}")

        let chunked = try DockerUnixSocketTransport.parseResponse(
            Data(
                "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\n{\"x\r\n4\r\n\":1}\r\n0\r\n\r\n".utf8
            ),
            maximumBodyBytes: 64
        )
        XCTAssertEqual(String(decoding: chunked.body, as: UTF8.self), "{\"x\":1}")
    }

    func testUnixSocketTransportReadsAFragmentedResponse() throws {
        let server = try UnixSocketFixtureServer(responseFragments: [
            Data("HTTP/1.1 200 OK\r\nContent-Len".utf8),
            Data("gth: 7\r\n\r\n{\"x\"".utf8),
            Data(":1}".utf8)
        ])
        let transport = DockerUnixSocketTransport(socketPath: server.socketPath)

        let response = try transport.execute(DockerAPIRequest(
            path: "/version",
            timeout: 1,
            maximumResponseBytes: 64
        ))

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(String(decoding: response.body, as: UTF8.self), "{\"x\":1}")
        XCTAssertTrue(server.wait())
    }

    func testUnixSocketTransportTimesOutWithoutAResponse() throws {
        let server = try UnixSocketFixtureServer(
            responseFragments: [],
            responseDelay: 0.2
        )
        let transport = DockerUnixSocketTransport(socketPath: server.socketPath)

        XCTAssertThrowsError(try transport.execute(DockerAPIRequest(
            path: "/version",
            timeout: 0.05,
            maximumResponseBytes: 64
        ))) { error in
            XCTAssertEqual(error as? DockerTransportError, .timedOut)
        }
        XCTAssertTrue(server.wait())
    }

    func testUnixHTTPParserRejectsOversizedAndMalformedResponses() {
        XCTAssertThrowsError(try DockerUnixSocketTransport.parseResponse(
            Data("HTTP/1.1 200 OK\r\nContent-Length: 7\r\n\r\n{\"x\":1}".utf8),
            maximumBodyBytes: 4
        )) { error in
            XCTAssertEqual(error as? DockerTransportError, .responseTooLarge)
        }
        XCTAssertThrowsError(try DockerUnixSocketTransport.parseResponse(
            Data("not-http".utf8),
            maximumBodyBytes: 64
        )) { error in
            XCTAssertEqual(error as? DockerTransportError, .malformedResponse)
        }
        XCTAssertThrowsError(try DockerUnixSocketTransport.parseResponse(
            Data(
                "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n1\r\nb\r\n0\r\n\r\n".utf8
            ),
            maximumBodyBytes: 64,
            maximumChunkCount: 1
        )) { error in
            XCTAssertEqual(error as? DockerTransportError, .responseTooLarge)
        }
        XCTAssertThrowsError(try DockerUnixSocketTransport.parseResponse(
            Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".utf8),
            maximumBodyBytes: 64,
            deadline: ProcessInfo.processInfo.systemUptime - 1
        )) { error in
            XCTAssertEqual(error as? DockerTransportError, .timedOut)
        }
        XCTAssertThrowsError(try DockerUnixSocketTransport.parseResponse(
            Data(
                "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n\r\n0\r\n\r\n".utf8
            ),
            maximumBodyBytes: 64
        )) { error in
            XCTAssertEqual(error as? DockerTransportError, .malformedResponse)
        }
    }

    private func failedSnapshot(_ error: DockerTransportError) -> WorkloadSnapshot {
        DockerWorkloadProvider(
            transport: FixtureDockerTransport(error: error)
        ).fetchSnapshot()
    }

    private var fixtureResponses: [String: String] {
        [
            "/version": #"{"Platform":{"Name":"Docker Desktop"},"Version":"27.1.1","ApiVersion":"1.46"}"#,
            "/containers/json?all=1": """
            [
              {
                "Id":"abc123",
                "Names":["/web"],
                "Image":"example/web:latest",
                "ImageID":"sha256:image1",
                "Created":1800000000,
                "State":"running",
                "Status":"Up 3 minutes (unhealthy)",
                "Ports":[{"IP":"127.0.0.1","PrivatePort":80,"PublicPort":8080,"Type":"tcp"}],
                "Labels":{
                  "com.docker.compose.project":"sample",
                  "com.docker.compose.service":"web",
                  "com.docker.compose.project.working_dir":"/missing/project",
                  "com.docker.compose.project.config_files":"/missing/compose.yml,/missing/compose.dev.yml"
                }
              }
            ]
            """,
            "/images/json?all=0": """
            [{"Id":"sha256:image1","RepoTags":["example/web:latest"],"Created":1700000000}]
            """,
            "/containers/abc123/json": """
            {
              "State":{"Status":"running","Health":{"Status":"unhealthy"}},
              "RestartCount":3,
              "Config":{
                "Labels":{
                  "com.docker.compose.project":"sample",
                  "com.docker.compose.service":"web",
                  "com.docker.compose.project.working_dir":"/missing/project",
                  "com.docker.compose.project.config_files":"/missing/compose.yml,/missing/compose.dev.yml"
                },
                "ExposedPorts":{"80/tcp":{},"443/tcp":{}}
              },
              "NetworkSettings":{
                "Ports":{
                  "80/tcp":[{"HostIp":"127.0.0.1","HostPort":"8080"}],
                  "443/tcp":null
                }
              },
              "Mounts":[{"Type":"volume","Name":"sample_data","Destination":"/var/lib/data"}]
            }
            """,
            "/containers/abc123/stats?stream=false&one-shot=true": Self.statsFixture
        ]
    }

    private static let versionFixture =
        #"{"Platform":{"Name":"Docker"},"Version":"27","ApiVersion":"1.46"}"#

    private static func oneShotStatsFixture(
        total: UInt64,
        system: UInt64,
        cpuCount: UInt64
    ) -> String {
        """
        {
          "cpu_stats":{
            "cpu_usage":{"total_usage":\(total)},
            "system_cpu_usage":\(system),
            "online_cpus":\(cpuCount)
          },
          "memory_stats":{"usage":1000,"limit":2000,"stats":{}}
        }
        """
    }

    private static let statsFixture = """
    {
      "cpu_stats":{
        "cpu_usage":{"total_usage":1500,"percpu_usage":[1,1,1,1]},
        "system_cpu_usage":10000,
        "online_cpus":4
      },
      "precpu_stats":{
        "cpu_usage":{"total_usage":1000,"percpu_usage":[1,1,1,1]},
        "system_cpu_usage":9000,
        "online_cpus":4
      },
      "memory_stats":{
        "usage":500000000,
        "limit":1000000000,
        "stats":{"inactive_file":100000000}
      }
    }
    """
}

private final class FixtureDockerTransport: DockerAPITransport, @unchecked Sendable {
    private let lock = NSLock()
    private let responses: [String: Data]
    private let error: DockerTransportError?
    private var recordedRequests: [DockerAPIRequest] = []

    init(responses: [String: String] = [:]) {
        self.responses = responses.mapValues { Data($0.utf8) }
        self.error = nil
    }

    init(error: DockerTransportError) {
        self.responses = [:]
        self.error = error
    }

    var requests: [DockerAPIRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }

    var requestedPaths: [String] { requests.map(\.path) }

    func execute(_ request: DockerAPIRequest) throws -> DockerAPIResponse {
        lock.lock()
        recordedRequests.append(request)
        lock.unlock()
        if let error { throw error }
        guard let response = responses[request.path] else {
            throw DockerTransportError.httpStatus(404)
        }
        guard response.count <= request.maximumResponseBytes else {
            throw DockerTransportError.responseTooLarge
        }
        return DockerAPIResponse(statusCode: 200, body: response)
    }
}

private final class SequenceFixtureDockerTransport: DockerAPITransport, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [String: [Data]]
    private var paths: [String] = []

    init(responses: [String: [String]]) {
        self.responses = responses.mapValues { $0.map { Data($0.utf8) } }
    }

    var requestedPaths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return paths
    }

    func execute(_ request: DockerAPIRequest) throws -> DockerAPIResponse {
        lock.lock()
        defer { lock.unlock() }
        paths.append(request.path)
        guard var values = responses[request.path], let first = values.first else {
            throw DockerTransportError.httpStatus(404)
        }
        if values.count > 1 {
            values.removeFirst()
            responses[request.path] = values
        }
        guard first.count <= request.maximumResponseBytes else {
            throw DockerTransportError.responseTooLarge
        }
        return DockerAPIResponse(statusCode: 200, body: first)
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ date: Date) {
        self.date = date
    }

    var value: Date {
        lock.lock()
        defer { lock.unlock() }
        return date
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        date = date.addingTimeInterval(interval)
        lock.unlock()
    }
}

private final class UnixSocketFixtureServer: @unchecked Sendable {
    let socketPath: String

    private let descriptor: Int32
    private let responseFragments: [Data]
    private let responseDelay: TimeInterval
    private let completion = DispatchSemaphore(value: 0)

    init(
        responseFragments: [Data],
        responseDelay: TimeInterval = 0
    ) throws {
        socketPath = "/tmp/mectrics-\(UUID().uuidString).sock"
        self.responseFragments = responseFragments
        self.responseDelay = responseDelay
        descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw POSIXError(.ENOTSOCK)
        }

        var address = sockaddr_un()
        let pathBytes = Array(socketPath.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count < capacity else {
            Darwin.close(descriptor)
            throw POSIXError(.ENAMETOOLONG)
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: capacity) {
                for (index, byte) in pathBytes.enumerated() {
                    $0[index] = CChar(bitPattern: byte)
                }
                $0[pathBytes.count] = 0
            }
        }
        Darwin.unlink(socketPath)
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(
                    descriptor,
                    $0,
                    socklen_t(MemoryLayout<sockaddr_un>.size)
                )
            }
        }
        guard bindResult == 0, Darwin.listen(descriptor, 1) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            Darwin.close(descriptor)
            Darwin.unlink(socketPath)
            throw POSIXError(code)
        }

        DispatchQueue.global(qos: .utility).async { [self] in
            serveOnce()
        }
    }

    deinit {
        Darwin.close(descriptor)
        Darwin.unlink(socketPath)
    }

    func wait() -> Bool {
        completion.wait(timeout: .now() + 1) == .success
    }

    private func serveOnce() {
        defer { completion.signal() }
        let client = Darwin.accept(descriptor, nil, nil)
        guard client >= 0 else { return }
        defer { Darwin.close(client) }

        var buffer = [UInt8](repeating: 0, count: 4_096)
        guard Darwin.recv(client, &buffer, buffer.count, 0) > 0 else { return }
        if responseDelay > 0 {
            Thread.sleep(forTimeInterval: responseDelay)
        }
        for fragment in responseFragments {
            let succeeded = fragment.withUnsafeBytes { bytes -> Bool in
                guard let base = bytes.baseAddress else { return true }
                var offset = 0
                while offset < bytes.count {
                    let written = Darwin.send(
                        client,
                        base.advanced(by: offset),
                        bytes.count - offset,
                        0
                    )
                    guard written > 0 else { return false }
                    offset += written
                }
                return true
            }
            if !succeeded { return }
        }
    }
}
