import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentGroupOwnershipSyncTests {
    @Test(arguments: [false, true])
    func ownershipUndoAndRedoCarryTheExactOwnerAfterAnOfflineArchive(redoArrivesFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let editor = fixture.first, archiver = fixture.second
        let owner = fixture.clientID, recipient = fixture.recipientID
        let group = try editor.store.createClientGroup(memberIDs: [owner, recipient], defaults: .init(duration: 60))
        let setup = try await fixture.upload(editor)
        #expect(setup.map(\.operation.id) == [group.revisionID])
        try await fixture.fetch([group.revisionID], on: archiver)
        let old = try archiver.store.clientProfile(id: recipient)
        let archive = try archiver.store.editClientArchive(true, clientID: recipient, expectedRevisionID: old.revisionID)
        let archiveID = archive.after.profile.revisionID
        #expect(try await fixture.upload(archiver).map(\.operation.id) == [archiveID])

        var recorded: GroupEditReceipt?
        let transferred = try editor.store.transferGroupOwnership(groupID: group.id, expectedRevisionID: group.revisionID,
            to: recipient, recording: { recorded = $0 })
        let receipt = try #require(recorded)
        let undone = try editor.store.restoreGroupEdit(receipt.before, ifCurrent: receipt.after)
        let pendingUndo = try fixture.restoreLocal(from: editor.store)
        #expect(try pendingUndo.prepareBackupExport().summary.pending == 2)
        #expect(try pendingUndo.clientGroups().first?.ownerID == owner)
        let redone = try editor.store.restoreGroupEdit(receipt.after, ifCurrent: undone.revision)
        let chain = [transferred.revisionID, undone.group.revisionID, redone.group.revisionID]
        let previous = [group.revisionID, transferred.revisionID, undone.group.revisionID]
        let pending = try await fixture.pending(editor)
        #expect(Set(pending.map(\.operation.id)) == Set(chain))
        for (index, id) in chain.enumerated() {
            let wire = try PracticeGroupSync.Revision.decode(#require(pending.first { $0.operation.id == id }), zone: .gmt)
            let expectedOwner = index == 1 ? owner : recipient
            #expect(wire.parents == [previous[index]] && wire.ownerID == expectedOwner)
            #expect(wire.ownerEligibilityWitness?.ownerID == expectedOwner)
            #expect(wire.members.map(\.clientID) == [owner, recipient])
        }
        let pendingRedo = try fixture.restoreLocal(from: editor.store)
        #expect(try pendingRedo.prepareBackupExport().summary.pending == 3)
        #expect(try pendingRedo.clientGroups().first?.ownerID == recipient)
        #expect(try await fixture.upload(editor) == pending)
        if redoArrivesFirst {
            try await fixture.fetch([chain[2]], on: archiver)
            #expect(try archiver.store.clientGroups().first?.ownerID == owner)
            #expect(try archiver.store.groupOwnerEligibilityConflicts().isEmpty)
        }
        try await fixture.fetch([chain[0]], on: archiver)
        let firstReview = try #require(try archiver.store.groupOwnerEligibilityConflicts().first)
        #expect(firstReview.affectedGroups.first?.observedHeads == [chain[0]])
        try await fixture.fetch([chain[1]], on: archiver)
        if !redoArrivesFirst {
            #expect(try archiver.store.groupOwnerEligibilityConflicts().isEmpty)
            #expect(try archiver.store.clientGroups().first?.ownerID == owner)
            try await fixture.fetch([chain[2]], on: archiver)
        }
        try await fixture.fetch([archiveID], on: editor)
        let review = try #require(try editor.store.groupOwnerEligibilityConflicts().first)
        #expect(try archiver.store.groupOwnerEligibilityConflicts() == [review])
        #expect(review.archiveRevisionID == archiveID && review.affectedGroups.first?.observedHeads == [chain[2]])
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: editor.store)
        let choice = try restored.second.store.resolveGroupOwnerEligibilityConflict(review, choice: .keepTransfer)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [choice])
        try await restored.fetch([choice], on: restored.first)
        for peer in [restored.first, restored.second] {
            #expect(try peer.store.groupOwnerEligibilityConflicts().isEmpty)
            #expect(try peer.store.clientGroups().first?.ownerID == recipient)
            #expect(try peer.store.clientProfile(id: recipient).client.isActive(on: review.archiveDate))
        }
        let current = try #require(try restored.first.store.clientGroups().first { $0.id == group.id })
        let renamed = try restored.first.store.updateGroupDefaults(groupID: current.id, expectedRevisionID: current.revisionID,
            defaults: .init(duration: current.defaults.duration, name: "Renamed practice group"))
        #expect(try await restored.upload(restored.first).map(\.operation.id) == [renamed.revisionID])
        try await restored.fetch([renamed.revisionID], on: restored.second)
        #expect(try restored.second.store.clientGroups().first?.defaults.name == "Renamed practice group")
        #expect(try restored.second.store.clientGroups().first?.ownerID == recipient)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true], [false, true])
    func groupCreationAndAnOfflineOwnerArchiveKeepTheRecordedPayer(keepOwner: Bool, chooseOnCreator: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let creator = fixture.first, archiver = fixture.second
        let owner = fixture.clientID, alternative = fixture.recipientID
        let group = try creator.store.createClientGroup(memberIDs: [owner, alternative],
                                                       defaults: .init(duration: 60, name: "Example pair"))
        let booked = try creator.store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                            at: time("2026-12-02", minute: 540))
        let settingUp = try await fixture.upload(creator)
        let groupRoot = try #require(settingUp.first { $0.operation.id == group.revisionID })
        let root = try PracticeGroupSync.Revision.decode(groupRoot, zone: .gmt)
        #expect(settingUp.count == 2 && root.parents.isEmpty && root.ownerID == owner && root.members.map(\.clientID) == [owner, alternative])
        #expect(root.ownerEligibilityWitness?.ownerID == owner)
        let session = try creator.store.groupAttendanceSession(for: booked)
        let payment = try creator.store.previewGroupAttendance([owner], in: session)
        let debit = UUID()
        #expect(payment.operation.decision?.purchaseID == fixture.purchaseID && payment.operation.decision?.payerID == owner)
        _ = try creator.store.saveGroupAttendance(payment, in: session, id: debit)
        let paid = try await fixture.upload(creator)
        #expect(paid.map(\.operation.id) == [debit])

        let profile = try archiver.store.clientProfile(id: owner)
        let archive = try archiver.store.editClientArchive(true, clientID: owner, expectedRevisionID: profile.revisionID)
        let archiveID = archive.after.profile.revisionID
        let contact = try fixture.edit(archiver) { $0.phone = "555-0174" }
        let savedArchive = try await fixture.upload(archiver)
        #expect(Set(savedArchive.map(\.operation.id)) == [archiveID, contact])
        try await fixture.fetch([contact, archiveID], on: creator)
        try await fixture.fetch(paid.map(\.operation.id) + settingUp.map(\.operation.id).reversed(), on: archiver)
        let review = try #require(try creator.store.groupOwnerEligibilityConflicts().first)
        #expect(try archiver.store.groupOwnerEligibilityConflicts() == [review])
        #expect(review.archiveRevisionID == archiveID && review.clientID == owner && review.affectedGroups.map(\.id) == [group.id])
        #expect(review.affectedGroups.first?.isFoundingOwner == true)
        let open = try fixture.restoreLocal(from: creator.store, expectedRemainingSessions: 1)
        #expect(try open.groupOwnerEligibilityConflicts() == [review])

        let chooser = chooseOnCreator ? creator : archiver
        let receiver = chooseOnCreator ? archiver : creator
        let choice: GroupOwnerEligibilityConflict.Choice = keepOwner ? .keepTransfer : .keepArchive(owners: [group.id: alternative])
        let choiceID = try chooser.store.resolveGroupOwnerEligibilityConflict(review, choice: choice)
        let pending = try await fixture.pending(chooser)
        let receipt = try #require(pending.first)
        #expect(pending.map(\.operation.id) == [choiceID] && receipt.operation.recordType == PracticeGroupOwnerEligibilitySync.recordType)
        let payload = try #require(JSONSerialization.jsonObject(with: Data(receipt.operation.payloadJSON.utf8)) as? [String: Any])
        #expect(payload["archiveID"] as? String == archiveID.uuidString && payload["profileHeads"] as? [String] == [contact.uuidString])
        let backup = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 1)
        #expect(try backup.prepareBackupExport().summary.pending == 1)
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([choiceID, choiceID], on: receiver)
        for peer in [chooser, receiver] {
            #expect(try peer.store.groupOwnerEligibilityConflicts().isEmpty)
            #expect(try peer.store.clientGroups().first?.ownerID == (keepOwner ? owner : alternative))
            #expect(try peer.store.clientProfile(id: owner).client.isActive(on: review.archiveDate) == keepOwner)
            #expect(try peer.store.clientProfile(id: owner).details.phone == "555-0174")
            #expect(try peer.store.groupAttendanceReviews()[booked.id]?.decision?.payerID == owner)
            #expect(try peer.store.ledgerHistory().filter { $0.id == debit }.map(\.fact) == [.groupAttendance(payment.operation)])
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: backup, expectedRemainingSessions: 1)
        let after = try #require(try restored.second.store.clientGroups().first)
        let next = try restored.second.store.updateGroupDefaults(groupID: after.id, expectedRevisionID: after.revisionID,
            defaults: .init(duration: 60, name: "Renamed example pair"))
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [next.revisionID])
        try await restored.fetch([next.revisionID], on: restored.first)
        #expect(try restored.first.store.clientGroups().first?.defaults.name == "Renamed example pair")
        #expect(try restored.first.store.clientGroups().first?.ownerID == (keepOwner ? owner : alternative))
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func archiveAndRestoreUndoRedoKeepTheRecordedPayerAcrossOwnershipReview(keepTransfer: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let owner = keepTransfer ? fixture.first : fixture.second
        let editor = keepTransfer ? fixture.second : fixture.first
        let client = fixture.recipientID
        let archivedOn = "2026-12-03"
        let reviewedOn = "2026-12-06"
        let restoredOn = "2026-12-08"
        let prior = ClientArchivePeriod(archivedFrom: "2026-11-12", restoredFrom: "2026-11-15")
        let group = try owner.store.createClientGroup(memberIDs: [fixture.clientID, client], defaults: .init(duration: 60))
        let profile = try owner.store.clientProfile(id: client)
        var history = profile.details
        history.archivePeriods = [prior]
        let baseline = try owner.store.editClientProfile(clientID: client, expectedRevisionID: profile.revisionID,
            name: profile.client.name, details: history, fileLocations: [:]).after.profile
        let visit = try owner.store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                        at: time("2026-12-01", minute: 540))
        let attendance = try owner.store.groupAttendanceSession(for: visit)
        let paid = try owner.store.previewGroupAttendance([fixture.clientID], in: attendance)
        let debit = UUID()
        _ = try owner.store.saveGroupAttendance(paid, in: attendance, id: debit)
        let ledger = try owner.store.ledgerHistory()
        let balance: Decimal = 1
        let setup = try await fixture.upload(owner)
        try await fixture.fetch(setup.map(\.operation.id), on: editor)
        let followUp = try await fixture.upload(owner)
        try await fixture.fetch(followUp.map(\.operation.id), on: editor)

        let transferred = try owner.store.transferGroupOwnership(groupID: group.id,
            expectedRevisionID: group.revisionID, to: client)
        let archive = try editor.store.editClientArchive(true, clientID: client, expectedRevisionID: baseline.revisionID)
        let archiveID = archive.after.profile.revisionID
        let archived = try await fixture.upload(editor)
        try checkProfileReceipts(archived, snapshots: [archive.after], parent: baseline.revisionID)
        let archiveWire = try PracticeProfileSyncWire.projectedRevision(try #require(archived.first), zone: .gmt).wire
        let archiveWitness = try #require(archiveWire.ownerArchiveWitness)
        #expect(archiveWitness.civilDate == archivedOn)
        #expect(archiveWitness.groups.map(\.id) == [group.id] && archiveWitness.groups.first?.heads == [group.revisionID])
        try await fixture.fetch([archiveID], on: owner)
        let open = try #require(owner.store.groupOwnerEligibilityConflicts().first)
        #expect(open.archiveRevisionID == archiveID && open.archiveDate == archivedOn)

        let undoArchive = try editor.store.restoreClientProfileEdit(archive.before, ifCurrent: archive.after)
        let redoArchive = try editor.store.restoreClientProfileEdit(archive.after, ifCurrent: undoArchive)
        let undoID = undoArchive.profile.revisionID
        let redoID = redoArchive.profile.revisionID
        let archivePending = try await fixture.pending(editor)
        try checkProfileReceipts(archivePending, snapshots: [undoArchive, redoArchive], parent: archiveID)
        let archiveWitnesses = try archivePending.map { try PracticeProfileSyncWire.projectedRevision($0, zone: .gmt).wire.ownerArchiveWitness }
        #expect(archiveWitnesses == [nil, archiveWitness])
        #expect(try await fixture.upload(owner).map(\.operation.id) == [transferred.revisionID])
        try await fixture.fetch([transferred.revisionID], on: editor)
        let pendingReview = try #require(editor.store.groupOwnerEligibilityConflicts().first)
        let archiveBackup = try fixture.restoreLocal(from: editor.store, expectedRemainingSessions: balance)
        #expect(try archiveBackup.prepareBackupExport().summary.pending == 2)
        #expect(try archiveBackup.clientProfile(id: client) == redoArchive.profile)
        #expect(try archiveBackup.groupOwnerEligibilityConflicts() == [pendingReview])
        let resumedArchive = try await fixture.restore(from: archiveBackup, expectedRemainingSessions: balance)
        #expect(try resumedArchive.second.store.groupOwnerEligibilityConflicts() == [pendingReview])
        var resumedDetails = redoArchive.profile.details
        resumedDetails.notes = "Recovered archive history"
        let edited = try resumedArchive.second.store.editClientProfile(clientID: client, expectedRevisionID: redoID,
            name: redoArchive.profile.client.name, details: resumedDetails, fileLocations: [:]).after
        try checkProfileReceipts(try await resumedArchive.upload(resumedArchive.second), snapshots: [edited], parent: redoID)
        try await resumedArchive.fetch([edited.profile.revisionID], on: resumedArchive.first)
        #expect(try resumedArchive.first.store.clientProfile(id: client).details == resumedDetails)
        try await resumedArchive.checkCaughtUp()
        #expect(try await fixture.upload(editor) == archivePending)
        try await fixture.fetch([undoID], on: owner)
        #expect(try owner.store.groupOwnerEligibilityConflicts().isEmpty)
        #expect(try owner.store.clientProfile(id: client).details.archivePeriods == [prior])
        try await fixture.fetch([redoID, redoID], on: owner)
        let reopened = try #require(owner.store.groupOwnerEligibilityConflicts().first)
        #expect(reopened.id == open.id && reopened.profileHeads == [redoID])
        #expect(reopened.archiveRevisionID == redoID)
        #expect(try editor.store.groupOwnerEligibilityConflicts() == [reopened])

        let reviewer = try await fixture.anotherPeer(now: time(reviewedOn, minute: 540).start)
        #expect(try reviewer.store.groupOwnerEligibilityConflicts() == [reopened])
        let selection: GroupOwnerEligibilityConflict.Choice = keepTransfer ? .keepTransfer : .keepArchive(owners: [group.id: fixture.clientID])
        let choice = try reviewer.store.resolveGroupOwnerEligibilityConflict(reopened, choice: selection)
        let decision = try await fixture.upload(reviewer)
        #expect(decision.map(\.operation.id) == [choice])
        let operation = try #require(decision.first).operation
        #expect(operation.recordType == PracticeGroupOwnerEligibilitySync.recordType)
        let payload = try #require(JSONSerialization.jsonObject(with: Data(operation.payloadJSON.utf8)) as? [String: Any])
        #expect(payload["archiveID"] as? String == redoID.uuidString && payload["archiveDate"] as? String == archivedOn)
        #expect(payload["profileHeads"] as? [String] == [redoID.uuidString])
        for peer in [owner, editor] { try await fixture.fetch([choice], on: peer) }
        let actualArchiveDate: String
        if keepTransfer {
            #expect(try reviewer.store.clientProfile(id: client).client.isActive(on: archivedOn))
            #expect(try reviewer.store.clientProfile(id: client).details.archivePeriods == [prior])
            let returned = try reviewer.store.transferGroupOwnership(groupID: group.id, expectedRevisionID: transferred.revisionID,
                                                                    to: fixture.clientID)
            #expect(try await fixture.upload(reviewer).map(\.operation.id) == [returned.revisionID])
            for peer in [owner, editor] { try await fixture.fetch([returned.revisionID], on: peer) }
            let active = try reviewer.store.clientProfile(id: client)
            let laterArchive = try reviewer.store.editClientArchive(true, clientID: client, expectedRevisionID: active.revisionID).after
            try checkProfileReceipts(try await fixture.upload(reviewer), snapshots: [laterArchive], parent: active.revisionID)
            for peer in [owner, editor] { try await fixture.fetch([laterArchive.profile.revisionID], on: peer) }
            actualArchiveDate = reviewedOn
        } else {
            #expect(try reviewer.store.clientProfile(id: client).client.isArchived(on: archivedOn))
            actualArchiveDate = archivedOn
        }
        #expect(try await fixture.pendingInventory(reviewer).isEmpty)
        let restorer = try await fixture.anotherPeer(now: time(restoredOn, minute: 540).start)
        let inactive = try restorer.store.clientProfile(id: client)
        let reopenedPeriod = ClientArchivePeriod(archivedFrom: actualArchiveDate)
        let closedPeriod = ClientArchivePeriod(archivedFrom: actualArchiveDate, restoredFrom: restoredOn)
        #expect(inactive.details.archivePeriods == [prior, reopenedPeriod])
        let restore = try restorer.store.editClientArchive(false, clientID: client, expectedRevisionID: inactive.revisionID)
        let undoRestore = try restorer.store.restoreClientProfileEdit(restore.before, ifCurrent: restore.after)
        let redoRestore = try restorer.store.restoreClientProfileEdit(restore.after, ifCurrent: undoRestore)
        #expect(restore.after.profile.details.archivePeriods == [prior, closedPeriod])
        #expect(undoRestore.profile.details.archivePeriods == [prior, reopenedPeriod])
        #expect(redoRestore.profile.details.archivePeriods == [prior, closedPeriod])
        let restoreSnapshots = [restore.after, undoRestore, redoRestore]
        let pendingRestore = try await fixture.pending(restorer)
        try checkProfileReceipts(pendingRestore, snapshots: restoreSnapshots, parent: inactive.revisionID)
        let restoreWitnesses = try pendingRestore.map { try PracticeProfileSyncWire.projectedRevision($0, zone: .gmt).wire.ownerArchiveWitness }
        #expect(restoreWitnesses.map { $0?.civilDate } == [nil, actualArchiveDate, nil])
        let backup = try fixture.restoreLocal(from: restorer.store, expectedRemainingSessions: balance)
        #expect(try backup.prepareBackupExport().summary.pending == 3)
        #expect(try backup.clientProfile(id: client) == redoRestore.profile)
        #expect(try backup.groupOwnerEligibilityConflicts().isEmpty)
        let restored = try await fixture.restore(from: backup, expectedRemainingSessions: balance)
        #expect(try await fixture.upload(restorer) == pendingRestore)
        #expect(try await fixture.pendingInventory(restorer).isEmpty)
        let restoreIDs = restoreSnapshots.map(\.profile.revisionID)
        for snapshot in restoreSnapshots {
            try await fixture.fetch([snapshot.profile.revisionID], on: owner)
            #expect(try owner.store.clientProfile(id: client) == snapshot.profile)
            #expect(try owner.store.groupOwnerEligibilityConflicts().isEmpty)
        }
        try await fixture.fetch(Array(restoreIDs.reversed()) + [restoreIDs[2]], on: editor)
        for peer in [owner, editor] {
            #expect(try peer.store.clientProfile(id: client) == redoRestore.profile)
            #expect(try peer.store.groupOwnerEligibilityConflicts().isEmpty)
            #expect(try peer.store.ledgerHistory() == ledger)
        }
        try await fixture.checkCaughtUp()

        let newOwner = try await restored.anotherPeer(now: time(restoredOn, minute: 600).start)
        let groupBefore = try #require(newOwner.store.clientGroups().first)
        #expect(groupBefore.ownerID == fixture.clientID)
        let transfer = try newOwner.store.transferGroupOwnership(groupID: group.id, expectedRevisionID: groupBefore.revisionID, to: client)
        let next = try await restored.upload(newOwner)
        #expect(next.map(\.operation.id) == [transfer.revisionID])
        #expect(try await restored.pendingInventory(newOwner).isEmpty)
        let wire = try PracticeGroupSync.Revision.decode(try #require(next.first), zone: .gmt)
        #expect(wire.parents == [groupBefore.revisionID] && wire.ownerID == client)
        #expect(wire.ownerEligibilityWitness?.profileHeads == [redoRestore.profile.revisionID])
        #expect(wire.ownerEligibilityWitness?.civilDate == restoredOn)
        for peer in [restored.first, restored.second] {
            try await restored.fetch([transfer.revisionID, transfer.revisionID], on: peer)
            #expect(try peer.store.clientGroups().first?.ownerID == client)
            #expect(try peer.store.groupOwnerEligibilityConflicts().isEmpty)
            let outcome = try peer.store.groupAttendanceSession(for: visit).review
            #expect(outcome?.headIDs == [debit] && outcome?.decision?.payerID == fixture.clientID)
            #expect(outcome?.decision?.purchaseID == fixture.purchaseID)
            #expect(try peer.store.ledgerHistory() == ledger)
            #expect(try peer.store.soloPackageBalances()[fixture.clientID]?[DevelopmentProfileCloudFixture.package] == 1)
        }
        try await restored.checkCaughtUp()
    }

    private func checkProfileReceipts(_ entries: [PracticeSyncStoredOperation], snapshots: [ClientProfileSnapshot],
                                      parent: UUID) throws {
        #expect(entries.map(\.operation.id) == snapshots.map(\.profile.revisionID))
        var predecessor = parent
        for (entry, expected) in zip(entries, snapshots) {
            let revision = try PracticeProfileSyncWire.projectedRevision(entry, zone: .gmt)
            #expect(revision.wire.parents == [predecessor] && revision.wire.choice == nil)
            #expect(revision.wire.clientID == expected.profile.client.id && revision.wire.name == expected.profile.client.name)
            #expect(revision.details == expected.profile.details)
            predecessor = expected.profile.revisionID
        }
    }

    @Test(arguments: [false, true])
    func eitherPeerCanSettleAnArchiveAndTransferWithoutReassigningRecordedPayers(transferOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let transfer = transferOnFirst ? fixture.first : fixture.second
        let archive = transferOnFirst ? fixture.second : fixture.first
        let group = try transfer.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                         defaults: .init(duration: 60))
        let priorPeriod = ClientArchivePeriod(archivedFrom: "2026-11-12", restoredFrom: "2026-11-15")
        let oldProfile = try transfer.store.clientProfile(id: fixture.recipientID)
        var priorHistory = oldProfile.details
        priorHistory.archivePeriods = [priorPeriod]
        _ = try transfer.store.editClientProfile(clientID: fixture.recipientID, expectedRevisionID: oldProfile.revisionID,
            name: oldProfile.client.name, details: priorHistory, fileLocations: [:])
        let quote = try #require(transfer.store.packagePurchaseOffer(for: .personal(fixture.recipientID)).quote(
            DevelopmentProfileCloudFixture.package, sessions: 2, date: "2026-11-30", planID: fixture.originalPlan.id))
        let purchaseID = UUID()
        try transfer.store.recordPackagePurchase(quote, for: .personal(fixture.recipientID), id: purchaseID)

        let previouslyPaid = try transfer.store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                                      at: time("2026-12-01", minute: 540))
        let beforeArchive = try transfer.store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                                      at: time("2026-12-02", minute: 540))
        let onArchiveDate = try transfer.store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                                      at: time("2026-12-03", minute: 540))
        let paidSession = try transfer.store.groupAttendanceSession(for: previouslyPaid)
        let paid = try transfer.store.previewGroupAttendance([fixture.clientID], in: paidSession)
        #expect(paid.operation.decision?.payerID == fixture.clientID)
        #expect(paid.operation.decision?.purchaseID == fixture.purchaseID)
        _ = try transfer.store.saveGroupAttendance(paid, in: paidSession)
        let setup = try await fixture.upload(transfer)
        try await fixture.fetch(setup.map(\.operation.id), on: archive)
        let setupFollowUp = try await fixture.upload(transfer)
        try await fixture.fetch(setupFollowUp.map(\.operation.id), on: archive)
        let staleSession = try archive.store.groupAttendanceSession(for: onArchiveDate)
        let staleCharge = try archive.store.previewGroupAttendance([fixture.clientID], in: staleSession)
        #expect(staleCharge.operation.decision?.payerID == fixture.clientID)

        let active = try transfer.store.clientProfile(id: fixture.recipientID)
        let owner = try transfer.store.transferGroupOwnership(groupID: group.id, expectedRevisionID: group.revisionID,
                                                               to: fixture.recipientID)
        #expect(throws: ClientGroupError.transferGroupOwnershipFirst) {
            try transfer.store.setClientArchived(true, clientID: fixture.recipientID, expectedRevisionID: active.revisionID)
        }
        let archived = try archive.store.setClientArchived(true, clientID: fixture.recipientID, expectedRevisionID: active.revisionID)
        #expect(throws: ClientGroupError.memberUnavailable) {
            try archive.store.transferGroupOwnership(groupID: group.id, expectedRevisionID: group.revisionID, to: fixture.recipientID)
        }
        #expect(try await fixture.upload(transfer).map(\.operation.id) == [owner.revisionID])
        #expect(try await fixture.upload(archive).map(\.operation.id) == [archived.revisionID])
        try await fixture.fetch([owner.revisionID], on: archive)
        try await fixture.fetch([archived.revisionID], on: transfer)
        let review = try #require(try archive.store.groupOwnerEligibilityConflicts().first)
        #expect(review.archiveRevisionID == archived.revisionID)
        #expect(review.archiveDate == "2026-12-03")
        #expect(review.profileHeads == [archived.revisionID])
        #expect(review.affectedGroups.map(\.id) == [group.id])
        #expect(review.affectedGroups.first?.observedHeads == [owner.revisionID])
        #expect(review.affectedGroups.first?.eligibleOwners.map(\.id) == [fixture.clientID])
        let open = try fixture.restoreLocal(from: archive.store, expectedRemainingSessions: 3)
        #expect(try open.groupOwnerEligibilityConflicts() == [review])

        for peer in [transfer, archive] {
            #expect(try peer.store.groupOwnerEligibilityConflicts() == [review])
            let saved = try peer.store.groupAttendanceSession(for: previouslyPaid)
            let unchangedPayer = try peer.store.previewGroupAttendance([fixture.recipientID], in: saved)
            #expect(unchangedPayer.operation.decision?.payerID == fixture.clientID)
            #expect(unchangedPayer.operation.decision?.purchaseID == fixture.purchaseID)
            let historical = try peer.store.groupAttendanceSession(for: beforeArchive)
            let historicalCharge = try peer.store.previewGroupAttendance([fixture.clientID], in: historical)
            #expect(historicalCharge.operation.decision?.payerID == fixture.recipientID)
            #expect(historicalCharge.operation.decision?.purchaseID == purchaseID)
            #expect(try peer.store.soloPackageBalances()[fixture.clientID]?[DevelopmentProfileCloudFixture.package] == 1)
            #expect(try peer.store.soloPackageBalances()[fixture.recipientID]?[DevelopmentProfileCloudFixture.package] == 2)
            let inactiveSession = try peer.store.groupAttendanceSession(for: onArchiveDate)
            #expect(throws: ClientGroupError.chooseGroupOwner) {
                try peer.store.previewGroupAttendance([fixture.clientID], in: inactiveSession)
            }
        }
        #expect(throws: ClientGroupError.chooseGroupOwner) {
            try archive.store.saveGroupAttendance(staleCharge, in: staleSession)
        }
        try await fixture.checkCaughtUp()

        let selection: GroupOwnerEligibilityConflict.Choice = transferOnFirst ? .keepTransfer : .keepArchive(owners: [group.id: fixture.clientID])
        let choice = try archive.store.resolveGroupOwnerEligibilityConflict(review, choice: selection)
        let pending = try await fixture.pending(archive)
        #expect(pending.map(\.operation.id) == [choice])
        #expect(pending.first?.operation.recordType == PracticeGroupOwnerEligibilitySync.recordType)
        let choiceCopy = try fixture.restoreLocal(from: archive.store, expectedRemainingSessions: 3)
        let pendingChoiceIDs = try await choiceCopy.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM \(PracticeGroupOwnerEligibilitySync.outbox)") }
        #expect(pendingChoiceIDs == [choice])
        #expect(try choiceCopy.groupOwnerEligibilityConflicts().isEmpty)
        let expectedPeriods = transferOnFirst ? [priorPeriod] : [priorPeriod, .init(archivedFrom: "2026-12-03")]
        let selectedPayer = transferOnFirst ? fixture.recipientID : fixture.clientID
        #expect(try choiceCopy.clientProfile(id: fixture.recipientID).details.archivePeriods == expectedPeriods)

        let updated = try transfer.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: owner.revisionID,
            defaults: .init(duration: 60, name: "Example renamed group"))
        let independent = try await fixture.upload(transfer)
        try await fixture.fetch(independent.map(\.operation.id), on: archive)
        #expect(try await fixture.upload(archive) == pending)
        try await fixture.fetch([choice], on: transfer)
        for peer in [transfer, archive] {
            #expect(try peer.store.groupOwnerEligibilityConflicts().isEmpty)
            #expect(try peer.store.clientProfile(id: fixture.recipientID).details.archivePeriods == expectedPeriods)
            #expect(try peer.store.clientGroups().first?.revisionID == updated.revisionID)
            #expect(try peer.store.clientGroups().first?.defaults.name == "Example renamed group")
            #expect(try peer.store.clientGroups().first?.ownerID == selectedPayer)
            let session = try peer.store.groupAttendanceSession(for: onArchiveDate)
            let charge = try peer.store.previewGroupAttendance([fixture.clientID], in: session)
            #expect(charge.operation.decision?.payerID == selectedPayer)
            let saved = try peer.store.groupAttendanceSession(for: previouslyPaid)
            #expect(saved.review?.decision?.payerID == fixture.clientID)
            #expect(saved.review?.decision?.purchaseID == fixture.purchaseID)
            #expect(try peer.store.appointments().map(\.id) == [previouslyPaid.id, beforeArchive.id, onArchiveDate.id])
        }
        try await fixture.checkCaughtUp()

        let paidAfterChoice = try archive.store.groupAttendanceSession(for: onArchiveDate)
        let acceptedCharge = try archive.store.previewGroupAttendance([fixture.clientID], in: paidAfterChoice)
        let chargeID = UUID()
        _ = try archive.store.saveGroupAttendance(acceptedCharge, in: paidAfterChoice, id: chargeID)
        let debit = try await fixture.upload(archive)
        #expect(debit.map(\.operation.id) == [chargeID])
        try await fixture.fetch([chargeID], on: transfer)
        try await fixture.fetch([chargeID], on: transfer)
        for peer in [transfer, archive] {
            let settled = try peer.store.groupAttendanceSession(for: onArchiveDate)
            #expect(settled.review?.headIDs == [chargeID])
            #expect(settled.review?.decision?.payerID == selectedPayer)
            #expect(settled.review?.decision?.purchaseID == (transferOnFirst ? purchaseID : fixture.purchaseID))
            let unrelated = try peer.store.groupAttendanceSession(for: previouslyPaid)
            #expect(unrelated.review?.decision?.payerID == fixture.clientID)
            #expect(unrelated.review?.decision?.purchaseID == fixture.purchaseID)
            let balances = try peer.store.soloPackageBalances()
            #expect((balances[fixture.clientID]?[DevelopmentProfileCloudFixture.package] ?? 0) == (transferOnFirst ? 1 : 0))
            #expect(balances[fixture.recipientID]?[DevelopmentProfileCloudFixture.package] == (transferOnFirst ? 1 : 2))
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: choiceCopy, expectedRemainingSessions: 3)
        let old = try recovered.second.store.clientProfile(id: fixture.recipientID)
        var details = old.details
        details.notes = "Further fake detail after restoration"
        let later = try recovered.second.store.editClientProfile(clientID: fixture.recipientID, expectedRevisionID: old.revisionID,
            name: old.client.name, details: details, fileLocations: [:]).after.profile
        let next = try await recovered.upload(recovered.second)
        #expect(next.map(\.operation.id) == [later.revisionID])
        try await recovered.fetch([later.revisionID], on: recovered.first)
        #expect(try recovered.first.store.clientProfile(id: fixture.recipientID).details.archivePeriods == expectedPeriods)
        #expect(try recovered.first.store.clientProfile(id: fixture.recipientID).details.notes == details.notes)
        #expect(try recovered.first.store.clientGroups().first?.ownerID == selectedPayer)
        try await recovered.checkCaughtUp()

        if transferOnFirst {
            let effective = try #require(try recovered.first.store.clientGroups().first)
            let independentTransfer = try recovered.first.store.transferGroupOwnership(groupID: group.id,
                expectedRevisionID: effective.revisionID, to: fixture.clientID)
            _ = try await recovered.upload(recovered.first)
            try await recovered.fetch([independentTransfer.revisionID], on: recovered.second)
            let active = try recovered.second.store.clientProfile(id: fixture.recipientID)
            let intentionallyArchived = try recovered.second.store.setClientArchived(true, clientID: fixture.recipientID,
                expectedRevisionID: active.revisionID)
            #expect(intentionallyArchived.details.archivePeriods == [priorPeriod, .init(archivedFrom: "2026-12-03")])
            _ = try await recovered.upload(recovered.second)
            try await recovered.fetch([intentionallyArchived.revisionID], on: recovered.first)
            #expect(try recovered.first.store.clientProfile(id: fixture.recipientID).client.isArchived(on: "2026-12-03"))
            #expect(try recovered.first.store.groupOwnerEligibilityConflicts().isEmpty)
            try await recovered.checkCaughtUp()
        }
    }

    @Test func opposingOwnerChoicesReopenTheSameReviewAndAReplacementChoiceStillConverges() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let first = fixture.first
        let second = fixture.second
        let group = try first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID], defaults: .init(duration: 60))
        let root = try await fixture.upload(first)
        try await fixture.fetch(root.map(\.operation.id), on: second)
        let archivedProfile = try second.store.clientProfile(id: fixture.recipientID)
        let transfer = try first.store.transferGroupOwnership(groupID: group.id, expectedRevisionID: group.revisionID,
            to: fixture.recipientID)
        let archived = try second.store.setClientArchived(true, clientID: fixture.recipientID, expectedRevisionID: archivedProfile.revisionID)
        _ = try await fixture.upload(first)
        _ = try await fixture.upload(second)
        try await fixture.fetch([transfer.revisionID], on: second)
        try await fixture.fetch([archived.revisionID], on: first)
        let dispute = try #require(try first.store.groupOwnerEligibilityConflicts().first)
        #expect(try second.store.groupOwnerEligibilityConflicts() == [dispute])

        let left = try first.store.resolveGroupOwnerEligibilityConflict(dispute, choice: .keepTransfer)
        let right = try second.store.resolveGroupOwnerEligibilityConflict(dispute, choice: .keepArchive(owners: [group.id: fixture.clientID]))
        #expect(try !first.store.clientProfile(id: fixture.recipientID).client.isArchived(on: dispute.archiveDate))
        #expect(try second.store.clientGroups().first?.ownerID == fixture.clientID)
        _ = try await fixture.upload(first)
        _ = try await fixture.upload(second)
        try await fixture.fetch([right], on: first)
        try await fixture.fetch([left], on: second)
        let reopened = try #require(try first.store.groupOwnerEligibilityConflicts().first)
        #expect(reopened.id == dispute.id)
        #expect(Set(reopened.decisionHeads) == [left, right])
        for peer in [first, second] {
            #expect(try peer.store.groupOwnerEligibilityConflicts() == [reopened])
            #expect(try peer.store.clientGroups().first?.ownerID == fixture.recipientID)
            #expect(try peer.store.clientProfile(id: fixture.recipientID).client.isArchived(on: dispute.archiveDate))
        }

        let backup = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).slotitbackup")
        defer { try? FileManager.default.removeItem(at: backup) }
        _ = try first.store.exportBackup(to: backup)
        let later = try time("2026-12-06", minute: 540).start
        let latePractice = try PracticeStore(inMemoryWith: .gmt, now: { later })
        try latePractice.restoreBackup(latePractice.previewRestore(from: backup))
        let lateReview = try #require(try latePractice.groupOwnerEligibilityConflicts().first)
        #expect(lateReview.archiveDate == "2026-12-03")
        _ = try latePractice.resolveGroupOwnerEligibilityConflict(lateReview, choice: .keepTransfer)
        #expect(try latePractice.clientProfile(id: fixture.recipientID).client.isActive(on: "2026-12-03"))
        #expect(try latePractice.clientProfile(id: fixture.recipientID).client.isActive(on: "2026-12-06"))

        let selected = try second.store.resolveGroupOwnerEligibilityConflict(reopened, choice: .keepArchive(owners: [group.id: fixture.clientID]))
        #expect(try await fixture.upload(second).map(\.operation.id) == [selected])
        try await fixture.fetch([selected], on: first)
        for peer in [first, second] {
            #expect(try peer.store.groupOwnerEligibilityConflicts().isEmpty)
            #expect(try peer.store.clientGroups().first?.ownerID == fixture.clientID)
            #expect(try peer.store.clientProfile(id: fixture.recipientID).client.isArchived(on: reopened.archiveDate))
        }
        try await fixture.checkCaughtUp()

        let inactive = try first.store.clientProfile(id: fixture.recipientID)
        let active = try first.store.setClientArchived(false, clientID: fixture.recipientID, expectedRevisionID: inactive.revisionID)
        _ = try await fixture.upload(first)
        try await fixture.fetch([active.revisionID], on: second)
        let currentGroup = try #require(try first.store.clientGroups().first)
        #expect(currentGroup.ownerID == fixture.clientID)
        let newTransfer = try first.store.transferGroupOwnership(groupID: group.id, expectedRevisionID: currentGroup.revisionID,
            to: fixture.recipientID)
        #expect(try await fixture.upload(first).map(\.operation.id) == [newTransfer.revisionID])
        try await fixture.fetch([newTransfer.revisionID], on: second)
        for peer in [first, second] {
            #expect(try peer.store.clientGroups().first?.ownerID == fixture.recipientID)
            #expect(try peer.store.groupOwnerEligibilityConflicts().isEmpty)
        }
        try await fixture.checkCaughtUp()
    }

    @Test func aLateDifferentGroupPreservesTheReplacementAlreadySettledForTheFirstGroup() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 2)
        let thirdID = try #require(fixture.thirdClientID)
        let first = fixture.first
        let second = fixture.second
        let earlierGroup = try first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                             defaults: .init(duration: 60, name: "Example first group"))
        let laterGroup = try first.store.createClientGroup(memberIDs: [thirdID, fixture.recipientID],
                                                           defaults: .init(duration: 60, name: "Example second group"))
        let roots = try await fixture.upload(first)
        try await fixture.fetch(roots.map(\.operation.id), on: second)
        let delayed = try await fixture.anotherPeer()
        let laterTransfer = try delayed.store.transferGroupOwnership(groupID: laterGroup.id,
            expectedRevisionID: laterGroup.revisionID, to: fixture.recipientID)
        let earlierTransfer = try first.store.transferGroupOwnership(groupID: earlierGroup.id,
            expectedRevisionID: earlierGroup.revisionID, to: fixture.recipientID)
        let profile = try second.store.clientProfile(id: fixture.recipientID)
        let archived = try second.store.setClientArchived(true, clientID: fixture.recipientID, expectedRevisionID: profile.revisionID)
        _ = try await fixture.upload(first)
        _ = try await fixture.upload(second)
        try await fixture.fetch([earlierTransfer.revisionID], on: second)
        try await fixture.fetch([archived.revisionID], on: first)
        let earlier = try #require(try first.store.groupOwnerEligibilityConflicts().first)
        #expect(earlier.affectedGroups.map(\.id) == [earlierGroup.id])
        let firstChoice = try first.store.resolveGroupOwnerEligibilityConflict(earlier, choice: .keepArchive(owners: [earlierGroup.id: fixture.clientID]))
        _ = try await fixture.upload(first)
        try await fixture.fetch([firstChoice], on: second)

        _ = try await fixture.upload(delayed)
        try await fixture.fetch([laterTransfer.revisionID], on: first)
        try await fixture.fetch([laterTransfer.revisionID], on: second)
        let later = try #require(try second.store.groupOwnerEligibilityConflicts().first)
        #expect(later.id == earlier.id)
        #expect(later.affectedGroups.map(\.id) == [laterGroup.id])
        #expect(later.decisionHeads == [firstChoice])
        let laterChoice = try second.store.resolveGroupOwnerEligibilityConflict(later, choice: .keepTransfer)
        _ = try await fixture.upload(second)
        try await fixture.fetch([laterChoice], on: first)
        for endpoint in [first, second] {
            #expect(try endpoint.store.groupOwnerEligibilityConflicts().isEmpty)
            #expect(try endpoint.store.clientProfile(id: fixture.recipientID).client.isActive(on: later.archiveDate))
            #expect(try endpoint.store.clientGroups().first { $0.id == earlierGroup.id }?.ownerID == fixture.clientID)
            #expect(try endpoint.store.clientGroups().first { $0.id == laterGroup.id }?.ownerID == fixture.recipientID)
        }
        try await fixture.checkCaughtUp()
    }

    private func time(_ date: String, minute: Int) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: minute, zone: .gmt, duration: 60)
    }
}
