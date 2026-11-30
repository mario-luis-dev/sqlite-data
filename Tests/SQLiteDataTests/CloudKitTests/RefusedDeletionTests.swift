#if canImport(CloudKit)
  import CloudKit
  import CustomDump
  import Dependencies
  import SQLiteData
  import SQLiteDataTestSupport
  import Testing

  extension BaseCloudKitTests {
    /// CloudKit refuses to delete a record while another record points at it as its parent
    /// ("Record delete would violate validating reference", seen on iCloud on 2026-11-09). When
    /// another device added a record under one this device deleted, and this device hasn't fetched
    /// it yet, the deletion is refused.
    ///
    /// A deletion always wins: the deleted record never comes back on this device, the records
    /// added under it are deleted in iCloud, and the deletion is sent again. The mock refuses such
    /// deletions as iCloud does.
    @MainActor
    final class RefusedDeletionTests: BaseCloudKitTests, @unchecked Sendable {
      // * Local client creates a list, and it is sent.
      // * Another device adds a reminder to the list. This device hasn't fetched it.
      // * Local client deletes the list. CloudKit refuses the deletion.
      // => The list never comes back. The reminder is fetched, deleted in iCloud, and the list's
      //    deletion is sent again with it. Nothing is left on the device or the server.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test func refusedDeletionDeletesTheChildAddedElsewhereAndIsSentAgain() async throws {
        try await userDatabase.userWrite { db in
          try db.seed {
            RemindersList(id: 1, title: "Personal")
          }
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        try saveOnServer([reminderRecord(id: 1, remindersListID: 1)])
        try await userDatabase.userWrite { db in
          try RemindersList.find(1).delete().execute(db)
        }

        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        // NB: Between the refusal and the second deletion, the list is not on the device.
        try await userDatabase.read { db in
          try #expect(RemindersList.all.fetchCount(db) == 0)
        }
        #expect(try await flaggedRecordNames().contains(RemindersList.recordName(for: 1)))

        await syncEngine.refusedDeletionsSettled()

        try await userDatabase.read { db in
          try #expect(RemindersList.all.fetchCount(db) == 0)
          try #expect(Reminder.all.fetchCount(db) == 0)
        }
        #expect(
          Set(syncEngine.private.state.pendingRecordZoneChanges) == [
            .deleteRecord(RemindersList.recordID(for: 1)),
            .deleteRecord(Reminder.recordID(for: 1)),
          ]
        )

        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        await syncEngine.refusedDeletionsSettled()
        try await syncEngine.private.fetchChanges(CKSyncEngine.FetchChangesOptions())

        try await expectNothingLeft()
      }

      // * Local client creates a list, and it is sent.
      // * Another device adds a reminder to the list, and this device fetches it before sending
      //   its own deletion of the list. The reminder waits for its list.
      // * CloudKit refuses the list's deletion.
      // => Same as above: the waiting reminder is deleted in iCloud and the list's deletion is
      //    sent again.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test func refusedDeletionDeletesTheChildAlreadyWaitingOnTheDevice() async throws {
        try await userDatabase.userWrite { db in
          try db.seed {
            RemindersList(id: 1, title: "Personal")
          }
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        try await userDatabase.userWrite { db in
          try RemindersList.find(1).delete().execute(db)
        }
        try saveOnServer([reminderRecord(id: 1, remindersListID: 1)])
        try await syncEngine.private.fetchChanges(CKSyncEngine.FetchChangesOptions())
        #expect(try await unsyncedRecordNames() == [Reminder.recordName(for: 1)])

        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        await syncEngine.refusedDeletionsSettled()

        try await userDatabase.read { db in
          try #expect(RemindersList.all.fetchCount(db) == 0)
          try #expect(Reminder.all.fetchCount(db) == 0)
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        await syncEngine.refusedDeletionsSettled()
        try await syncEngine.private.fetchChanges(CKSyncEngine.FetchChangesOptions())

        try await expectNothingLeft()
      }

      // * Local client creates a record, and it is sent.
      // * Another device adds a child under it, and a grandchild under the child. This device
      //   hasn't fetched either.
      // * Local client deletes the record. CloudKit refuses the deletion.
      // => The child and the grandchild are deleted in iCloud, deepest first, with the record.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test func refusedDeletionDeletesEveryLevelAddedElsewhere() async throws {
        try await userDatabase.userWrite { db in
          try db.seed {
            ModelA.Draft(id: 1)
          }
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        let modelBRecord = CKRecord(recordType: ModelB.tableName, recordID: ModelB.recordID(for: 1))
        modelBRecord.setValue(1, forKey: "id", at: 30)
        modelBRecord.setValue(false, forKey: "isOn", at: 30)
        modelBRecord.setValue(1, forKey: "modelAID", at: 30)
        modelBRecord.parent = CKRecord.Reference(recordID: ModelA.recordID(for: 1), action: .none)
        let modelCRecord = CKRecord(recordType: ModelC.tableName, recordID: ModelC.recordID(for: 1))
        modelCRecord.setValue(1, forKey: "id", at: 30)
        modelCRecord.setValue("Note", forKey: "title", at: 30)
        modelCRecord.setValue(1, forKey: "modelBID", at: 30)
        modelCRecord.parent = CKRecord.Reference(recordID: ModelB.recordID(for: 1), action: .none)
        try saveOnServer([modelBRecord, modelCRecord])

        try await userDatabase.userWrite { db in
          try ModelA.find(1).delete().execute(db)
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        await syncEngine.refusedDeletionsSettled()

        try await userDatabase.read { db in
          try #expect(ModelA.all.fetchCount(db) == 0)
          try #expect(ModelB.all.fetchCount(db) == 0)
          try #expect(ModelC.all.fetchCount(db) == 0)
        }
        #expect(
          Set(syncEngine.private.state.pendingRecordZoneChanges) == [
            .deleteRecord(ModelA.recordID(for: 1)),
            .deleteRecord(ModelB.recordID(for: 1)),
            .deleteRecord(ModelC.recordID(for: 1)),
          ]
        )
        let batch = try #require(
          await syncEngine.nextRecordZoneChangeBatch(syncEngine: syncEngine.private)
        )
        #expect(
          batch.recordIDsToDelete.map(\.recordName) == [
            ModelC.recordName(for: 1),
            ModelB.recordName(for: 1),
            ModelA.recordName(for: 1),
          ]
        )

        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        await syncEngine.refusedDeletionsSettled()
        try await syncEngine.private.fetchChanges(CKSyncEngine.FetchChangesOptions())

        try await expectNothingLeft()
      }

      // * Another device adds a reminder to the list. This device hasn't fetched it.
      // * Local client deletes the list. CloudKit refuses the deletion, and this device's fetches
      //   deliver nothing for a while: CKSyncEngine fetches only once it learns of changes (seen
      //   on a simulator on 2026-11-30, where neither starts nor explicit fetches reached iCloud
      //   for half an hour).
      // * A later fetch delivers the reminder.
      // => The list stays deleted the whole time. Sent again once, refused again, it waits; when
      //    the reminder arrives, the reminder is deleted in iCloud and the list's deletion is sent
      //    again, without waiting for the next start.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test func refusedDeletionIsSettledWhenTheChildArrivesInALaterFetch() async throws {
        try await userDatabase.userWrite { db in
          try db.seed {
            RemindersList(id: 1, title: "Personal")
          }
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        try saveOnServer([reminderRecord(id: 1, remindersListID: 1)])
        try await userDatabase.userWrite { db in
          try RemindersList.find(1).delete().execute(db)
        }
        syncEngine.private._fetchesNothing.setValue(true)

        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        await syncEngine.refusedDeletionsSettled()
        #expect(
          syncEngine.private.state.pendingRecordZoneChanges == [
            .deleteRecord(RemindersList.recordID(for: 1))
          ]
        )
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        await syncEngine.refusedDeletionsSettled()
        #expect(syncEngine.private.state.pendingRecordZoneChanges.isEmpty)
        #expect(try await flaggedRecordNames() == [RemindersList.recordName(for: 1)])
        try await userDatabase.read { db in
          try #expect(RemindersList.all.fetchCount(db) == 0)
          try #expect(Reminder.all.fetchCount(db) == 0)
        }

        syncEngine.private._fetchesNothing.setValue(false)
        try await syncEngine.private.fetchChanges(CKSyncEngine.FetchChangesOptions())
        await syncEngine.refusedDeletionsSettled()

        try await userDatabase.read { db in
          try #expect(RemindersList.all.fetchCount(db) == 0)
          try #expect(Reminder.all.fetchCount(db) == 0)
        }
        #expect(
          Set(syncEngine.private.state.pendingRecordZoneChanges) == [
            .deleteRecord(RemindersList.recordID(for: 1)),
            .deleteRecord(Reminder.recordID(for: 1)),
          ]
        )
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        await syncEngine.refusedDeletionsSettled()
        try await syncEngine.private.fetchChanges(CKSyncEngine.FetchChangesOptions())

        try await expectNothingLeft()
      }

      // * The list's deletion is refused, and the reminder added elsewhere is queued for deletion
      //   with the list.
      // * Before they are sent, the other device adds a second reminder to the list.
      // * CloudKit refuses the list's deletion again.
      // => The second reminder goes the same way, and the third attempt deletes the list.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test func deletionRefusedAgainIsSettledAgain() async throws {
        try await userDatabase.userWrite { db in
          try db.seed {
            RemindersList(id: 1, title: "Personal")
          }
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        try saveOnServer([reminderRecord(id: 1, remindersListID: 1)])
        try await userDatabase.userWrite { db in
          try RemindersList.find(1).delete().execute(db)
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        await syncEngine.refusedDeletionsSettled()

        try saveOnServer([reminderRecord(id: 2, remindersListID: 1)])
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        try await userDatabase.read { db in
          try #expect(RemindersList.all.fetchCount(db) == 0)
        }
        #expect(serverRecordNames() == [RemindersList.recordName(for: 1), Reminder.recordName(for: 2)])

        await syncEngine.refusedDeletionsSettled()
        #expect(
          Set(syncEngine.private.state.pendingRecordZoneChanges) == [
            .deleteRecord(RemindersList.recordID(for: 1)),
            .deleteRecord(Reminder.recordID(for: 2)),
          ]
        )
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        await syncEngine.refusedDeletionsSettled()
        try await syncEngine.private.fetchChanges(CKSyncEngine.FetchChangesOptions())

        try await expectNothingLeft()
      }

      // * The list's deletion is refused, and iCloud can't be reached to check what is under it.
      // => The list stays deleted on the device, flagged, through any fetch, and the deletion
      //    waits. The next start, with iCloud reachable, deletes the reminder and the list.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test func refusedDeletionWaitsWhenICloudCantBeReached() async throws {
        try await userDatabase.userWrite { db in
          try db.seed {
            RemindersList(id: 1, title: "Personal")
          }
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        try saveOnServer([reminderRecord(id: 1, remindersListID: 1)])
        try await userDatabase.userWrite { db in
          try RemindersList.find(1).delete().execute(db)
        }
        container.privateCloudDatabase.state.withValue {
          $0.recordsLookupError = CKError(.networkUnavailable)
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        await syncEngine.refusedDeletionsSettled()

        #expect(syncEngine.private.state.pendingRecordZoneChanges.isEmpty)
        #expect(try await flaggedRecordNames() == [RemindersList.recordName(for: 1)])
        let editedList = try #require(serverRecord(RemindersList.recordID(for: 1)))
        editedList.setValue("Edited elsewhere", forKey: "title", at: 60)
        try saveOnServer([editedList])
        try await syncEngine.private.fetchChanges(CKSyncEngine.FetchChangesOptions())
        try await userDatabase.read { db in
          try #expect(RemindersList.all.fetchCount(db) == 0)
          try #expect(Reminder.all.fetchCount(db) == 0)
        }

        container.privateCloudDatabase.state.withValue { $0.recordsLookupError = nil }
        syncEngine.stop()
        try await syncEngine.start()
        try await syncEngine.processPendingDatabaseChanges(scope: .private)

        #expect(
          Set(syncEngine.private.state.pendingRecordZoneChanges) == [
            .deleteRecord(RemindersList.recordID(for: 1)),
            .deleteRecord(Reminder.recordID(for: 1)),
          ]
        )
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        await syncEngine.refusedDeletionsSettled()
        try await syncEngine.private.fetchChanges(CKSyncEngine.FetchChangesOptions())

        try await expectNothingLeft()
      }

      // * The list's deletion is refused, and the second deletion is throttled by CloudKit, which
      //   keeps it queued.
      // * A fetch delivers the list.
      // => The list stays deleted, and the retried deletion goes through.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test func throttledSecondDeletionStaysQueuedAndFlagged() async throws {
        try await userDatabase.userWrite { db in
          try db.seed {
            RemindersList(id: 1, title: "Personal")
          }
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        try saveOnServer([reminderRecord(id: 1, remindersListID: 1)])
        try await userDatabase.userWrite { db in
          try RemindersList.find(1).delete().execute(db)
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        await syncEngine.refusedDeletionsSettled()

        _ = await syncEngine.nextRecordZoneChangeBatch(syncEngine: syncEngine.private)
        // NB: CKSyncEngine keeps a change that failed with a retryable error in its pending
        //     changes, and the mock never removed it.
        await syncEngine.handleEvent(
          .sentRecordZoneChanges(
            savedRecords: [],
            failedRecordSaves: [],
            deletedRecordIDs: [],
            failedRecordDeletes: [
              RemindersList.recordID(for: 1): CKError(.requestRateLimited),
              Reminder.recordID(for: 1): CKError(.requestRateLimited),
            ]
          ),
          syncEngine: syncEngine.private
        )
        #expect(
          try await flaggedRecordNames() == [
            RemindersList.recordName(for: 1), Reminder.recordName(for: 1),
          ]
        )
        // NB: A fetch from an older change token delivers both records.
        syncEngine.private.state.withState { $0.changeTag = 0 }
        try await syncEngine.private.fetchChanges(CKSyncEngine.FetchChangesOptions())
        try await userDatabase.read { db in
          try #expect(RemindersList.all.fetchCount(db) == 0)
          try #expect(Reminder.all.fetchCount(db) == 0)
        }

        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        await syncEngine.refusedDeletionsSettled()
        try await syncEngine.private.fetchChanges(CKSyncEngine.FetchChangesOptions())

        try await expectNothingLeft()
      }

      // * Another device on a newer version adds, under the list, a record of a table this
      //   version doesn't know. This device can't delete it, so CloudKit keeps refusing the
      //   list's deletion.
      // => The deletion is sent again once after the refusal, then waits, flagged, for the next
      //    start instead of being sent over and over. The list never comes back.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test func deletionRefusedForAnUnknownRecordIsNotSentOverAndOver() async throws {
        try await userDatabase.userWrite { db in
          try db.seed {
            RemindersList(id: 1, title: "Personal")
          }
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        let unknownRecord = CKRecord(
          recordType: "unknownNotes",
          recordID: CKRecord.ID(recordName: "1:unknownNotes", zoneID: syncEngine.defaultZone.zoneID)
        )
        unknownRecord.setValue(1, forKey: "id", at: 30)
        unknownRecord.parent = CKRecord.Reference(
          recordID: RemindersList.recordID(for: 1),
          action: .none
        )
        try saveOnServer([unknownRecord])
        try await userDatabase.userWrite { db in
          try RemindersList.find(1).delete().execute(db)
        }

        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        await syncEngine.refusedDeletionsSettled()
        #expect(
          syncEngine.private.state.pendingRecordZoneChanges == [
            .deleteRecord(RemindersList.recordID(for: 1))
          ]
        )

        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        await syncEngine.refusedDeletionsSettled()
        #expect(syncEngine.private.state.pendingRecordZoneChanges.isEmpty)
        #expect(try await flaggedRecordNames() == [RemindersList.recordName(for: 1)])
        try await userDatabase.read { db in
          try #expect(RemindersList.all.fetchCount(db) == 0)
        }
        #expect(serverRecordNames().contains(RemindersList.recordName(for: 1)))

        syncEngine.stop()
        try await syncEngine.start()
        try await syncEngine.processPendingDatabaseChanges(scope: .private)
        #expect(
          syncEngine.private.state.pendingRecordZoneChanges == [
            .deleteRecord(RemindersList.recordID(for: 1))
          ]
        )

        // NB: Refused again, and held again: one attempt per start.
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        await syncEngine.refusedDeletionsSettled()
        #expect(syncEngine.private.state.pendingRecordZoneChanges.isEmpty)
        #expect(try await flaggedRecordNames() == [RemindersList.recordName(for: 1)])
        try await userDatabase.read { db in
          try #expect(RemindersList.all.fetchCount(db) == 0)
        }
      }

      // * The list's deletion is refused while iCloud can't be reached.
      // * Before it is sent again, the person brings the list back (a backup restore or an
      //   import writes it again with the same id).
      // => What the person brought back stays: the list is uploaded again, the reminder another
      //    device added under it arrives, and nothing is deleted at the next start.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test func listBroughtBackAfterRefusalStaysWithWhatWasAddedUnderIt() async throws {
        try await userDatabase.userWrite { db in
          try db.seed {
            RemindersList(id: 1, title: "Personal")
          }
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        try saveOnServer([reminderRecord(id: 1, remindersListID: 1)])
        try await userDatabase.userWrite { db in
          try RemindersList.find(1).delete().execute(db)
        }
        container.privateCloudDatabase.state.withValue {
          $0.recordsLookupError = CKError(.networkUnavailable)
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        await syncEngine.refusedDeletionsSettled()

        try await withDependencies {
          $0.currentTime.now += 60
        } operation: {
          try await userDatabase.userWrite { db in
            try RemindersList.insert { RemindersList(id: 1, title: "Personal") }.execute(db)
          }
        }
        #expect(try await flaggedRecordNames() == [])
        container.privateCloudDatabase.state.withValue { $0.recordsLookupError = nil }

        try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        if !syncEngine.private.state.pendingRecordZoneChanges.isEmpty {
          try await syncEngine.processPendingRecordZoneChanges(scope: .private)
        }
        try await syncEngine.private.fetchChanges(CKSyncEngine.FetchChangesOptions())

        syncEngine.stop()
        try await syncEngine.start()
        try await syncEngine.processPendingDatabaseChanges(scope: .private)
        #expect(
          !syncEngine.private.state.pendingRecordZoneChanges.contains {
            if case .deleteRecord = $0 { return true }
            return false
          }
        )

        try await userDatabase.read { db in
          try #expect(RemindersList.all.fetchAll(db) == [RemindersList(id: 1, title: "Personal")])
          try #expect(Reminder.all.fetchCount(db) == 1)
        }
        #expect(
          serverRecordNames() == [RemindersList.recordName(for: 1), Reminder.recordName(for: 1)]
        )
        #expect(try await flaggedRecordNames() == [])
        #expect(try await unsyncedRecordNames() == [])
      }

      // The other device's side: it has the list and the reminder it added. The device that
      // deleted the list deletes both in iCloud, and this device fetches the deletions.
      // => Nothing is left on this device: no row, no metadata, nothing waiting, whether the
      //    deletions arrive together, the reminder's first, or the list's first.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test(arguments: [DeletionArrival.together, .reminderFirst, .listFirst])
      func otherDeviceReceivesBothDeletionsAndKeepsNothing(
        _ arrival: DeletionArrival
      ) async throws {
        try await userDatabase.userWrite { db in
          try db.seed {
            RemindersList(id: 1, title: "Personal")
            Reminder(id: 1, title: "Get milk", remindersListID: 1)
          }
        }
        try await syncEngine.processPendingRecordZoneChanges(scope: .private)

        switch arrival {
        case .together:
          try deleteOnServer([Reminder.recordID(for: 1), RemindersList.recordID(for: 1)])
          try await syncEngine.private.fetchChanges(CKSyncEngine.FetchChangesOptions())
        case .reminderFirst:
          try deleteOnServer([Reminder.recordID(for: 1)])
          try await syncEngine.private.fetchChanges(CKSyncEngine.FetchChangesOptions())
          try deleteOnServer([RemindersList.recordID(for: 1)])
          try await syncEngine.private.fetchChanges(CKSyncEngine.FetchChangesOptions())
        case .listFirst:
          // NB: The list's deletion is delivered by hand in a batch of its own, then the fetch
          //     delivers both.
          try deleteOnServer([Reminder.recordID(for: 1), RemindersList.recordID(for: 1)])
          await syncEngine.handleEvent(
            .fetchedRecordZoneChanges(
              modifications: [],
              deletions: [(RemindersList.recordID(for: 1), RemindersList.tableName)]
            ),
            syncEngine: syncEngine.private
          )
          try await syncEngine.private.fetchChanges(CKSyncEngine.FetchChangesOptions())
        }
        await syncEngine.refusedDeletionsSettled()

        try await userDatabase.read { db in
          try #expect(RemindersList.all.fetchCount(db) == 0)
          try #expect(Reminder.all.fetchCount(db) == 0)
        }
        #expect(try await metadataRecordNames() == [])
        #expect(try await unsyncedRecordNames() == [])
        #expect(syncEngine.private.state.pendingRecordZoneChanges.isEmpty)
      }

      enum DeletionArrival: Sendable, CustomStringConvertible {
        case together, reminderFirst, listFirst
        var description: String {
          switch self {
          case .together: "together"
          case .reminderFirst: "reminderFirst"
          case .listFirst: "listFirst"
          }
        }
      }

      /// A reminder as another device saves it.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func reminderRecord(id: Int, remindersListID: Int) -> CKRecord {
        let record = CKRecord(recordType: Reminder.tableName, recordID: Reminder.recordID(for: id))
        record.setValue(id, forKey: "id", at: 30)
        record.setValue(false, forKey: "isCompleted", at: 30)
        record.setValue("Get milk", forKey: "title", at: 30)
        record.setValue(remindersListID, forKey: "remindersListID", at: 30)
        record.parent = CKRecord.Reference(
          recordID: RemindersList.recordID(for: remindersListID),
          action: .none
        )
        return record
      }

      /// Nothing of the deleted records on the device or the server.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func expectNothingLeft(
        sourceLocation: SourceLocation = #_sourceLocation
      ) async throws {
        try await userDatabase.read { db in
          try #expect(RemindersList.all.fetchCount(db) == 0, sourceLocation: sourceLocation)
          try #expect(Reminder.all.fetchCount(db) == 0, sourceLocation: sourceLocation)
          try #expect(ModelA.all.fetchCount(db) == 0, sourceLocation: sourceLocation)
          try #expect(ModelB.all.fetchCount(db) == 0, sourceLocation: sourceLocation)
          try #expect(ModelC.all.fetchCount(db) == 0, sourceLocation: sourceLocation)
        }
        #expect(serverRecordNames() == [], sourceLocation: sourceLocation)
        #expect(try await flaggedRecordNames() == [], sourceLocation: sourceLocation)
        #expect(try await metadataRecordNames() == [], sourceLocation: sourceLocation)
        #expect(try await unsyncedRecordNames() == [], sourceLocation: sourceLocation)
        #expect(
          syncEngine.private.state.pendingRecordZoneChanges.isEmpty,
          sourceLocation: sourceLocation
        )
      }

      /// The record names waiting on this device for a parent that hasn't arrived.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func unsyncedRecordNames() async throws -> Set<String> {
        try await syncEngine.metadatabase.read { db in
          Set(try UnsyncedRecordID.all.fetchAll(db).map(\.recordName))
        }
      }
    }
  }
#endif
