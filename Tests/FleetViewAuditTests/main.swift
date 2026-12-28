import Foundation

// Test registry. Without XCTest there is no runtime discovery, so suites are listed explicitly —
// which has the side benefit of reading as a table of contents for what the audit engine promises.
//
//     swift run FleetViewAuditTests

func suite<T: XCTestCase>(_ name: String,
                          _ type: T.Type,
                          _ cases: [(String, (T) -> () throws -> Void)]) -> (String, [Test]) {
    (name, cases.map { label, method in
        Test(label) {
            let instance = T()
            instance.setUp()
            defer { instance.tearDown() }
            try method(instance)()
        }
    })
}

let suites: [(String, [Test])] = [
    suite("Codex live rollouts", CodexRolloutTests.self, [
        ("interactive CLI sources", CodexRolloutTests.testSources),
        ("long turns, partial UTF-8 and follow-ups", CodexRolloutTests.testLivePrompt),
        ("legacy events and file replacement", CodexRolloutTests.testLegacyAndReplacement),
        ("clipboard attachments", CodexRolloutTests.testScreenshotPrompt),
        ("resume IDs and pane titles", CodexRolloutTests.testIdentity),
        ("unambiguous recovery", CodexRolloutTests.testRecovery),
        ("approval choices", CodexRolloutTests.testApproval),
    ]),
    suite("AuditValue — the wire format", AuditValueTests.self, [
        ("object keys are sorted", AuditValueTests.testObjectKeysAreSorted),
        ("newlines and tabs are escaped", AuditValueTests.testNewlinesAndTabsAreEscaped),
        ("other control characters are escaped", AuditValueTests.testOtherControlCharactersBecomeUnicodeEscapes),
        ("quotes and backslashes are escaped", AuditValueTests.testQuotesAndBackslashesAreEscaped),
        ("integers and booleans do not collapse", AuditValueTests.testIntegersAndBooleansDoNotCollapse),
        ("whole doubles print without a decimal point", AuditValueTests.testWholeDoublesPrintWithoutDecimalPoint),
        ("non-finite doubles become null", AuditValueTests.testNonFiniteDoublesBecomeNull),
        ("compact drops nil and null", AuditValueTests.testCompactDropsNilAndNull),
        ("nested structures encode", AuditValueTests.testNestedStructuresEncode),
        ("encoded output parses as JSON", AuditValueTests.testEncodedOutputParsesAsJSON),
        ("CJK survives a round trip", AuditValueTests.testCJKSurvivesRoundTrip),
    ]),

    suite("Identifiers — ULID and UUIDv7", IdentifiersTests.self, [
        ("ULID is 26 characters", IdentifiersTests.testULIDIsCanonicalLength),
        ("ULID uses the Crockford alphabet", IdentifiersTests.testULIDUsesCrockfordAlphabetOnly),
        ("ULIDs sort by time", IdentifiersTests.testULIDsSortByTime),
        ("ULIDs in the same millisecond stay ordered", IdentifiersTests.testULIDsInSameMillisecondStayOrdered),
        ("UUIDv7 has UUID shape", IdentifiersTests.testUUIDv7HasUUIDShape),
        ("UUIDv7 sets version and variant nibbles", IdentifiersTests.testUUIDv7SetsVersionAndVariantNibbles),
        ("UUIDv7 sorts chronologically as strings", IdentifiersTests.testUUIDv7SortsChronologicallyAsPlainStrings),
        ("UUIDv7 encodes the timestamp", IdentifiersTests.testUUIDv7EncodesTheTimestampInTheFirst48Bits),
        ("UUIDv7 same-millisecond ids are unique", IdentifiersTests.testUUIDv7SameMillisecondIdsAreUniqueAndOrdered),
    ]),

    suite("SnapshotDiff — change detection", SnapshotDiffTests.self, [
        ("addition is detected", SnapshotDiffTests.testAdditionIsDetected),
        ("removal is detected", SnapshotDiffTests.testRemovalIsDetected),
        ("modification reports only changed fields", SnapshotDiffTests.testModificationReportsOnlyChangedFields),
        ("identical snapshots produce nothing", SnapshotDiffTests.testIdenticalSnapshotsProduceNothing),
        ("appearing and disappearing fields are changes", SnapshotDiffTests.testAppearingAndDisappearingFieldsAreChanges),
        ("different kinds with the same id do not collide", SnapshotDiffTests.testDifferentKindsWithTheSameIdDoNotCollide),
        ("ordering is deterministic", SnapshotDiffTests.testOrderingIsDeterministic),
    ]),

    suite("StateAuditor — changes become events", StateAuditorTests.self, [
        ("creation captures identity fields", StateAuditorTests.testCreationCapturesIdentityFields),
        ("removal is logged", StateAuditorTests.testRemovalIsLogged),
        ("rename becomes its own event", StateAuditorTests.testRenameBecomesItsOwnEvent),
        ("status change becomes its own event", StateAuditorTests.testStatusChangeBecomesItsOwnEvent),
        ("cluster membership change becomes its own event", StateAuditorTests.testClusterMembershipChangeBecomesItsOwnEvent),
        ("transcript and session collapse into one event", StateAuditorTests.testTranscriptAndSessionCollapseIntoOneEvent),
        ("an unclassified field is still logged", StateAuditorTests.testUnclassifiedFieldStillProducesAnEvent),
        ("an unknown entity kind falls back to generic", StateAuditorTests.testUnknownEntityKindFallsBackToAGenericEvent),
        ("ignored fields are suppressed", StateAuditorTests.testIgnoredFieldsAreSuppressed),
        ("an ignored field does not mask a real change", StateAuditorTests.testIgnoredFieldDoesNotMaskARealChange),
        ("an operation that changes nothing is still logged", StateAuditorTests.testOperationThatChangesNothingIsStillLogged),
        ("a failed operation is logged as an alert", StateAuditorTests.testFailedOperationIsLoggedAsAnAlert),
        ("intent rides along on derived events", StateAuditorTests.testIntentRidesAlongOnDerivedEvents),
        ("intent does not overwrite derived fields", StateAuditorTests.testIntentDoesNotOverwriteDerivedFields),
        ("selecting a terminal is logged", StateAuditorTests.testSelectingATerminalIsLogged),
        ("actor is attached to every event", StateAuditorTests.testActorIsAttachedToEveryEvent),
        ("several entities each produce events", StateAuditorTests.testSeveralEntitiesEachProduceTheirOwnEvents),
        ("messages are human readable", StateAuditorTests.testMessagesAreHumanReadable),
    ]),

    suite("AuditContext — who did it", AuditContextTests.self, [
        ("fallback applies outside any scope", AuditContextTests.testFallbackAppliesOutsideAnyScope),
        ("scope overrides the fallback", AuditContextTests.testScopeOverridesTheFallback),
        ("scope is restored afterwards", AuditContextTests.testScopeIsRestoredAfterwards),
        ("scopes nest", AuditContextTests.testScopesNest),
        ("scope is restored when the body throws", AuditContextTests.testScopeIsRestoredWhenTheBodyThrows),
        ("trace is inherited by inner scopes", AuditContextTests.testTraceIsInheritedByInnerScopes),
        ("scope returns the body's value", AuditContextTests.testScopeReturnsTheBodysValue),
        ("context is per thread", AuditContextTests.testContextIsPerThread),
        ("auditor stamps the ambient actor", AuditContextTests.testAuditorStampsTheAmbientActorOntoEmittedEvents),
        ("an explicit actor wins", AuditContextTests.testExplicitActorOnAnEventWins),
    ]),

    suite("Envelope and sinks", EnvelopeAndSinkTests.self, [
        ("a line is single-line valid JSON", EnvelopeAndSinkTests.testLineIsSingleLineValidJSON),
        ("envelope carries ECS and resource fields", EnvelopeAndSinkTests.testEnvelopeCarriesTheECSAndResourceFields),
        ("target keeps both id and name", EnvelopeAndSinkTests.testTargetKeepsBothIdAndName),
        ("network actor fields are promoted to ECS top level", EnvelopeAndSinkTests.testNetworkActorFieldsArePromotedToECSTopLevel),
        ("desktop events carry no network fields", EnvelopeAndSinkTests.testDesktopEventsCarryNoNetworkFields),
        ("sequence increments monotonically", EnvelopeAndSinkTests.testSequenceIncrementsMonotonically),
        ("timestamp has milliseconds and an offset", EnvelopeAndSinkTests.testTimestampCarriesAnOffsetAndMilliseconds),
        ("empty sections are omitted, not null", EnvelopeAndSinkTests.testEmptySectionsAreOmittedRatherThanNull),
        ("an oversized event is truncated below the atomic-write limit", EnvelopeAndSinkTests.testOversizedEventIsTruncatedBelowTheAtomicWriteLimit),
        ("normal events are not truncated", EnvelopeAndSinkTests.testNormalEventsAreNotTruncated),
        ("file sink writes a header then events", EnvelopeAndSinkTests.testFileSinkWritesHeaderThenEvents),
        ("file sink appends rather than overwrites", EnvelopeAndSinkTests.testFileSinkAppendsRatherThanOverwrites),
        ("two instances writing at once never tear a line", EnvelopeAndSinkTests.testTwoInstancesWritingAtOnceNeverTearALine),
        ("file sink creates private files", EnvelopeAndSinkTests.testFileSinkCreatesPrivateFiles),
        ("a disabled auditor writes nothing", EnvelopeAndSinkTests.testDisabledAuditorWritesNothing),
        ("the failure helper produces an alert", EnvelopeAndSinkTests.testFailureHelperProducesAnAlert),
    ]),

    suite("Web requests — attribution and noise control", WebRequestTests.self, [
        ("loopback is recognised", WebRequestTests.testLoopbackIsRecognised),
        ("private ranges are LAN", WebRequestTests.testPrivateRangesAreLAN),
        ("the CGNAT range is Tailscale", WebRequestTests.testCGNATRangeIsTailscale),
        ("addresses just outside CGNAT are not", WebRequestTests.testAddressesJustOutsideCGNATAreNotTailscale),
        ("public addresses are recognised", WebRequestTests.testPublicAddressesAreRecognised),
        ("IPv4-mapped IPv6 is unwrapped", WebRequestTests.testIPv4MappedIPv6IsUnwrapped),
        ("request line and query are parsed", WebRequestTests.testRequestLineAndQueryAreParsed),
        ("header names are case-insensitive", WebRequestTests.testHeaderNamesAreCaseInsensitive),
        ("cookies are parsed", WebRequestTests.testCookiesAreParsed),
        ("a missing cookie header is empty", WebRequestTests.testMissingCookieHeaderIsEmpty),
        ("forwarded-for keeps only the first hop", WebRequestTests.testForwardedForKeepsOnlyTheFirstHop),
        ("FleetView tools identify themselves", WebRequestTests.testFleetViewToolsIdentifyThemselves),
        ("malformed requests are rejected", WebRequestTests.testMalformedRequestsAreRejected),
        ("polled endpoints are not audited per request", WebRequestTests.testPolledEndpointsAreNotAuditedPerRequest),
        ("mutating endpoints are audited", WebRequestTests.testMutatingEndpointsAreAudited),
        ("documents are not audited per request", WebRequestTests.testDocumentsAreNotAuditedPerRequest),
        ("the first request starts a session", WebRequestTests.testFirstRequestStartsASession),
        ("a known session is reused", WebRequestTests.testKnownSessionIsReused),
        ("a stale cookie starts a fresh session", WebRequestTests.testAStaleCookieStartsAFreshSession),
        ("a cookieless poller reuses its session", WebRequestTests.testACookielessPollerReusesItsSession),
        ("different cookieless clients stay separate", WebRequestTests.testDifferentCookielessClientsStaySeparate),
        ("a cookie always wins over the fallback", WebRequestTests.testACookieAlwaysWinsOverTheFallback),
        ("a cookieless client does not adopt an expired session", WebRequestTests.testACookielessClientDoesNotAdoptAnExpiredSession),
        ("favicon is not audited", WebRequestTests.testFaviconIsNotAudited),
        ("rollups collect poll counts then reset", WebRequestTests.testRollupsCollectPollCountsAndThenReset),
        ("idle sessions expire once", WebRequestTests.testIdleSessionsExpireAndAreReturnedOnce),
        ("selection changes are tracked", WebRequestTests.testSelectionChangeIsTracked),
        ("a session becomes a web actor", WebRequestTests.testSessionBecomesAWebActorWithNetworkFields),
        ("device labels are readable", WebRequestTests.testDeviceLabelsAreReadable),
    ]),

    suite("Panel versioning", PanelVersioningTests.self, [
        ("identical content is not archived twice", PanelVersioningTests.testIdenticalContentIsNotArchivedTwice),
        ("changed content is captured", PanelVersioningTests.testChangedContentIsCaptured),
        ("the first ever panel is captured", PanelVersioningTests.testFirstEverPanelIsCaptured),
        ("empty content is rejected", PanelVersioningTests.testEmptyContentIsRejected),
        ("truncation is detected but not fatal", PanelVersioningTests.testTruncationIsDetectedButNotFatal),
        ("the digest is stable", PanelVersioningTests.testDigestIsStable),
        ("title comes from the document title", PanelVersioningTests.testTitleComesFromTheDocumentTitle),
        ("title falls back to the first heading", PanelVersioningTests.testTitleFallsBackToTheFirstHeading),
        ("title strips nested markup", PanelVersioningTests.testTitleStripsNestedMarkup),
        ("a title-less panel is allowed", PanelVersioningTests.testTitlelessPanelIsAllowed),
        ("the Write tool is matched by path", PanelVersioningTests.testWriteToolIsMatchedByPath),
        ("a bash heredoc is matched by command", PanelVersioningTests.testBashHeredocIsMatchedByCommand),
        ("unrelated tool calls do not match", PanelVersioningTests.testUnrelatedToolCallsDoNotMatch),
        ("panel.json writes are not panel writes", PanelVersioningTests.testPanelDataWritesDoNotCountAsPanelWrites),
        ("a hook match wins outright", PanelVersioningTests.testAHookMatchWinsOutright),
        ("the most recent hook match wins", PanelVersioningTests.testTheMostRecentHookMatchWins),
        ("stale hook matches are ignored", PanelVersioningTests.testStaleHookMatchesAreIgnored),
        ("a single active terminal is inferred", PanelVersioningTests.testASingleActiveTerminalIsInferred),
        ("several active terminals stay ambiguous", PanelVersioningTests.testSeveralActiveTerminalsStayAmbiguous),
        ("nothing known is recorded as unknown", PanelVersioningTests.testNothingKnownIsRecordedAsUnknown),
        ("the version filename is the uuid", PanelVersioningTests.testVersionFilenameIsTheUUID),
        ("the index line carries provenance", PanelVersioningTests.testIndexLineIsValidJSONWithProvenance),
        ("audit data carries the same provenance", PanelVersioningTests.testAuditDataCarriesTheSameProvenance),
        ("rollback links back to what it restored", PanelVersioningTests.testRollbackKeepsALinkToWhatItRestored),
        ("ambiguous attribution lists candidates", PanelVersioningTests.testAmbiguousAttributionListsCandidates),
    ]),

    suite("Model projection — Codable to audited fields", ModelProjectionTests.self, [
        ("every field is projected", ModelProjectionTests.testEveryFieldIsProjected),
        ("booleans do not become integers", ModelProjectionTests.testBooleansDoNotBecomeIntegers),
        ("UUIDs become strings", ModelProjectionTests.testUUIDsBecomeStrings),
        ("nil optionals are absent, not null", ModelProjectionTests.testNilOptionalsAreAbsentRatherThanNull),
        ("dropped keys are excluded", ModelProjectionTests.testDroppedKeysAreExcluded),
        ("a newly added field needs no registration", ModelProjectionTests.testANewlyAddedFieldNeedsNoRegistration),
        ("nested values survive", ModelProjectionTests.testNestedValuesSurvive),
        ("non-object values project to nothing", ModelProjectionTests.testNonObjectValuesProjectToNothing),
        ("the JSON bridge handles every scalar", ModelProjectionTests.testJSONBridgeHandlesEveryScalar),
    ]),

    suite("End to end — a whole session on disk", IntegrationTests.self, [
        ("the whole narrative is recorded", IntegrationTests.testTheWholeNarrativeIsRecorded),
        ("every line is one record under the atomic limit", IntegrationTests.testEveryLineIsOneRecordUnderTheAtomicLimit),
        ("each event is attributed to whoever caused it", IntegrationTests.testEachEventIsAttributedToWhoeverCausedIt),
        ("the log never contains a secret", IntegrationTests.testTheLogNeverContainsASecret),
        ("conversation content is referenced, never copied", IntegrationTests.testConversationContentIsReferencedNeverCopied),
        ("a panel version says which conversation produced it", IntegrationTests.testPanelVersionSaysWhichConversationProducedIt),
        ("sequence numbers have no gaps", IntegrationTests.testSequenceNumbersHaveNoGaps),
        ("event ids sort in written order", IntegrationTests.testEventIdsSortInWrittenOrder),
        ("a reader can follow one request end to end", IntegrationTests.testAReaderCanFollowOneRequestEndToEnd),
    ]),

    suite("Redaction — secrets never reach the log", RedactionTests.self, [
        ("environment assignments are masked", RedactionTests.testEnvironmentAssignmentIsMasked),
        ("password and token flags are masked", RedactionTests.testPasswordAndTokenFlagsAreMasked),
        ("authorization headers are masked", RedactionTests.testAuthorizationHeadersAreMasked),
        ("basic-auth credentials are masked", RedactionTests.testBasicAuthCredentialsAreMasked),
        ("well-known token shapes are masked anywhere", RedactionTests.testWellKnownTokenShapesAreMaskedAnywhere),
        ("ordinary commands are untouched", RedactionTests.testOrdinaryCommandsAreUntouched),
        ("redaction is reported", RedactionTests.testRedactionIsReported),
        ("redaction is idempotent", RedactionTests.testRedactionIsIdempotent),
    ]),

    suite("File window — text survives a round trip", FileTextTests.self, [
        ("LF round-trips unchanged", FileTextTests.testLFRoundTripsUnchanged),
        ("CRLF is LF inside and CRLF on disk", FileTextTests.testCRLFIsLFInsideAndCRLFOnDisk),
        ("a BOM is stripped and restored", FileTextTests.testBOMIsStrippedAndRestored),
        ("mixed line endings are read-only", FileTextTests.testMixedLineEndingsAreReadOnly),
        ("what cannot round-trip is read-only", FileTextTests.testWhatCannotRoundTripIsReadOnly),
        ("invalid UTF-8 has no text", FileTextTests.testInvalidUTF8HasNoText),
        ("binary is a NUL in the first 8 KB", FileTextTests.testBinaryIsANulInTheFirst8K),
        ("long lines are noticed", FileTextTests.testLongLines),
    ]),

    suite("File window — saving changes nothing else", FileSaveTests.self, [
        ("saves when the base matches", FileSaveTests.testSavesWhenTheBaseMatches),
        ("a changed file is a conflict and is left alone", FileSaveTests.testAChangedFileIsAConflictAndIsLeftAlone),
        ("force overwrites", FileSaveTests.testForceOverwrites),
        ("permissions survive", FileSaveTests.testPermissionsSurvive),
        ("a symlink stays a symlink", FileSaveTests.testASymlinkStaysASymlink),
        ("a hard link is written in place", FileSaveTests.testAHardLinkIsWrittenInPlace),
        ("extended attributes survive", FileSaveTests.testExtendedAttributesSurvive),
        ("nothing is left beside the file", FileSaveTests.testNothingIsLeftBesideTheFile),
        ("the modification time moves", FileSaveTests.testTheModificationTimeMoves),
        ("the web refuses a hard link", FileSaveTests.testTheWebRefusesAHardLink),
        ("a read-only mode survives", FileSaveTests.testReadOnlyModeSurvives),
        ("a missing file fails", FileSaveTests.testAMissingFileFails),
    ]),

    suite("File window — history", GitHistoryTests.self, [
        ("log reads commits, counts and agents", GitHistoryTests.testLogReadsCommitsWithCountsAndAgents),
        ("changes of a commit and of the working tree", GitHistoryTests.testChangesOfACommitAndOfTheWorkingTree),
        ("branches and their merge base", GitHistoryTests.testBranchesAndMergeBase),
        ("a remote's HEAD is not a branch", GitHistoryTests.testRemoteHeadIsNotABranch),
    ]),

    suite("File window — a path typed into a card", PathReferenceTests.self, [
        ("a plain path goes as it is", PathReferenceTests.testPlainPaths),
        ("a path that needs quotes is quoted for its reader", PathReferenceTests.testQuoting),
        ("a control character in a path is refused", PathReferenceTests.testControlCharactersAreRefused),
    ]),

    suite("File window — git, read-only", GitReaderTests.self, [
        ("status parses every kind of record", GitReaderTests.testStatusParsesEveryKindOfRecord),
        ("grep output parses", GitReaderTests.testGrepOutputParses),
        ("reading never touches the index", GitReaderTests.testReadingNeverTouchesTheIndex),
        ("HEAD is read as it would be checked out", GitReaderTests.testHeadIsReadAsItWouldBeCheckedOut),
        ("check-ignore", GitReaderTests.testCheckIgnore),
    ]),

    suite("File window — HEAD blobs are cached within a budget", BlobCacheTests.self, [
        ("evicts the oldest past the budget", BlobCacheTests.testEvictsOldestPastTheBudget),
        ("a huge blob is not cached", BlobCacheTests.testAHugeBlobIsNotCached),
    ]),

    suite("File window — quick open and authorship", FuzzyMatchTests.self, [
        ("prefers the file name", FuzzyMatchTests.testPrefersTheFileName),
        ("all letters in order", FuzzyMatchTests.testAllLettersInOrder),
    ]),

    suite("File window — which files a tool call writes", EditedPathsTests.self, [
        ("Claude tools", EditedPathsTests.testClaudeTools),
        ("Codex patch headers", EditedPathsTests.testCodexPatchHeaders),
    ]),

    suite("Wire — /state and /ping as server and app see them", WireTests.self, [
        ("a full /state round-trips without losing a key", WireTests.testFullStateRoundTripsWithoutLosingAKey),
        ("an older server's /state decodes", WireTests.testStateFromAnOlderServerDecodes),
        ("/ping names the machine; an older one decodes", WireTests.testPingNamesTheMachineAndAnOlderPingStillDecodes),
        ("a real /state round-trips (FV_WIRE_STATE)", WireTests.testARealStateRoundTripsWhenGiven),
    ]),

    suite("Pairing — codes, tokens and devices.json", PairingTests.self, [
        ("a code is 8 letters from the unambiguous alphabet", PairingTests.testCodeShapeAndAlphabet),
        ("a code is accepted typed loosely, and only once", PairingTests.testTheCodeIsAcceptedTypedLooselyAndOnlyOnce),
        ("an expired code is refused", PairingTests.testAnExpiredCodeIsRefused),
        ("wrong guesses burn the code", PairingTests.testWrongGuessesBurnTheCode),
        ("a new offer replaces the old", PairingTests.testANewOfferReplacesTheOld),
        ("the token authenticates; only its hash is stored", PairingTests.testTheTokenAuthenticatesAndOnlyItsHashIsStored),
        ("a revoked token is refused and stays listed", PairingTests.testARevokedTokenIsRefusedAndStaysListed),
        ("devices survive a relaunch", PairingTests.testDevicesSurviveARelaunch),
        ("lastSeen is coarse", PairingTests.testLastSeenIsCoarse),
        ("Authorization: Bearer parsing", PairingTests.testBearerHeaderParsing),
        ("an unreadable devices.json is never written over", PairingTests.testAnUnreadableFileIsNeverWrittenOver),
        ("one bad row costs only that row, and blocks saving", PairingTests.testOneBadRowCostsOnlyThatRowAndBlocksSaving),
        ("the QR link round-trips", PairingTests.testPairingLinkRoundTrips),
        ("the QR link refuses what it cannot use", PairingTests.testPairingLinkRefusesWhatItCannotUse),
    ]),

    suite("Connection — routes, the race, backoff, MacConnection", ConnectionTests.self, [
        ("candidates are LAN first, without repeats", ConnectionTests.testCandidatesAreLANFirstWithoutRepeats),
        ("IPv6 routes are bracketed", ConnectionTests.testIPv6RoutesAreBracketed),
        ("refresh follows the Mac but never forgets an address", ConnectionTests.testRefreshFollowsTheMacButNeverForgetsAnAddress),
        ("the LAN wins at home even when the tailnet answers first", ConnectionTests.testTheLANWinsAtHomeEvenWhenTheTailnetAnswersFirst),
        ("away from home the tailnet wins after grace", ConnectionTests.testAwayFromHomeTheTailnetWinsAfterGraceNotAfterEveryTimeout),
        ("another Mac at the old address is not taken", ConnectionTests.testAnotherMacAtTheOldAddressIsNotTaken),
        ("all failing fast loses fast", ConnectionTests.testAllFailingFastLosesFast),
        ("nothing answering ends at the deadline", ConnectionTests.testNothingAnsweringEndsAtTheDeadline),
        ("a verified route beats an unverified better one", ConnectionTests.testAVerifiedRouteBeatsAnUnverifiedBetterOne),
        ("an older server is still reachable", ConnectionTests.testAnOlderServerIsStillReachable),
        ("backoff doubles to its cap; jitter only shortens", ConnectionTests.testBackoffDoublesToItsCapAndJitterOnlyShortens),
        ("offline after two rounds; recovery is automatic", ConnectionTests.testOfflineIsSaidAfterTwoRoundsAndRecoveryIsAutomatic),
        ("reconnect cuts a backoff wait short", ConnectionTests.testReconnectCutsABackoffWaitShort),
        ("stop says stopped", ConnectionTests.testStopSaysStopped),
    ]),

    suite("APIClient — what goes over the wire", APIClientTests.self, [
        ("every request carries the token", APIClientTests.testEveryRequestCarriesTheToken),
        ("a long poll sends its tag; 304 is not modified", APIClientTests.testALongPollSendsItsTagAndA304IsNotModified),
        ("fresh state decodes with its tag", APIClientTests.testFreshStateDecodesWithItsTag),
        ("401 means pair again", APIClientTests.testA401MeansPairAgain),
        ("a pairing refusal says why and how many tries are left", APIClientTests.testAPairingRefusalSaysWhyAndHowManyTriesAreLeft),
    ]),

    suite("WebSocket — RFC 6455 framing for /stream and /term", WebSocketTests.self, [
        ("the accept key matches the RFC", WebSocketTests.testAcceptKeyMatchesTheRFC),
        ("upgrade headers are recognised", WebSocketTests.testUpgradeHeadersAreRecognised),
        ("the RFC's example frames", WebSocketTests.testRFCExampleFrames),
        ("every length encoding, and bytes one at a time", WebSocketTests.testLengthsAcrossTheirEncodingsAndBytesArrivingOneAtATime),
        ("control frames interleave with fragments", WebSocketTests.testControlFramesInterleaveWithFragments),
        ("close carries its code", WebSocketTests.testCloseCarriesItsCode),
        ("what the server must refuse", WebSocketTests.testWhatTheServerMustRefuse),
    ]),

    suite("Stream — /stream's messages", StreamEventTests.self, [
        ("which status changes ring", StreamEventTests.testWhichChangesRing),
        ("events round-trip and leave out what they do not carry", StreamEventTests.testEventsRoundTripAndLeaveOutWhatTheyDoNotCarry),
    ]),
]

exit(TestRunner.run(suites))
