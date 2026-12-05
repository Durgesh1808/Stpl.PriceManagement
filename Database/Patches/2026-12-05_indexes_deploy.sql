/*
    Index and statistics tidy-up for STPL_Pricing - 5 Dec 2026.

    Every index in the repo's schema scripts is already present on STPL_Pricing; nothing was
    skipped at deployment. This script adds what SQL Server's own missing-index statistics
    asked for (gathered since 2 Sep 2026), and does routine maintenance.

    Tables here are small (largest about 34,000 rows), so each step takes seconds. Web Edition
    has no ONLINE index builds: each step briefly locks its table, so run it outside the
    busiest hours. Safe to run more than once.

      1. IX_DepartureFare_Tour  key (TourId, Amount), INCLUDE adds PreviousAmount.
         - usp_GetFares (Revision page, every load) reads PreviousAmount, which the index
           did not carry: a key lookup per fare row. SQL Server's estimate: 93% cheaper.
         - "AwaitingFares" (TourId = x AND Amount IS NULL, in usp_GetTourList and the fare
           request list) can now seek on both columns.
      2. IX_LivePriceSnapshot_Occupancy (OccupancyId) INCLUDE (Price), new.
         - The "live twin price" lookups in usp_GetPendingChanges and usp_GetTourList.
           Also covers the foreign key to Occupancy.
      3. Rebuild 8 indexes that are 37-91% fragmented.
      4. Refresh statistics on 4 tables changed by more than 20% since their last update.

    Rollback: 2026-12-05_indexes_rollback.sql (steps 1 and 2; steps 3 and 4 change no definitions).
*/
USE STPL_Pricing;
GO

/* 1. IX_DepartureFare_Tour: add Amount to the key and PreviousAmount to the INCLUDE. */
CREATE NONCLUSTERED INDEX IX_DepartureFare_Tour
    ON intlgit.DepartureFare (TourId, Amount)
    INCLUDE (TourDepartureId, FareBandId, PreviousAmount)
    WITH (DROP_EXISTING = ON);
GO

/* 2. IX_LivePriceSnapshot_Occupancy: new. */
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE object_id = OBJECT_ID('intlgit.LivePriceSnapshot') AND name = 'IX_LivePriceSnapshot_Occupancy')
    CREATE NONCLUSTERED INDEX IX_LivePriceSnapshot_Occupancy
        ON intlgit.LivePriceSnapshot (OccupancyId)
        INCLUDE (Price);
GO

/* 3. Rebuild fragmented indexes. */
ALTER INDEX IX_Activity_Tour             ON intlgit.Activity             REBUILD;
ALTER INDEX PK_VersionSnapshotFare       ON intlgit.VersionSnapshotFare  REBUILD;
ALTER INDEX PK_DepartureFare             ON intlgit.DepartureFare        REBUILD;
ALTER INDEX PK_LivePriceSnapshot         ON intlgit.LivePriceSnapshot    REBUILD;
ALTER INDEX PK_PriceConfirmation         ON intlgit.PriceConfirmation    REBUILD;
ALTER INDEX PK_VersionSnapshotPrice      ON intlgit.VersionSnapshotPrice REBUILD;
ALTER INDEX PK_DepartureFlight           ON intlgit.DepartureFlight      REBUILD;
ALTER INDEX PK_FareSubmissionLine        ON intlgit.FareSubmissionLine   REBUILD;
GO

/* 4. Refresh statistics that have gone stale. (A rebuild in step 3 already refreshes the
      statistics of the index it rebuilds; this covers the column statistics too.) */
UPDATE STATISTICS intlgit.PublishedPriceOverride WITH FULLSCAN;
UPDATE STATISTICS intlgit.Activity               WITH FULLSCAN;
UPDATE STATISTICS intlgit.DepartureFare          WITH FULLSCAN;
UPDATE STATISTICS intlgit.ChangeSetRow           WITH FULLSCAN;
GO

/* Check: both rows should be listed, with the columns shown. */
SELECT OBJECT_NAME(i.object_id) AS tbl, i.name AS idx,
       STUFF((SELECT ',' + c.name FROM sys.index_columns ic JOIN sys.columns c
              ON c.object_id = ic.object_id AND c.column_id = ic.column_id
              WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 0
              ORDER BY ic.key_ordinal FOR XML PATH('')), 1, 1, '') AS key_columns,
       STUFF((SELECT ',' + c.name FROM sys.index_columns ic JOIN sys.columns c
              ON c.object_id = ic.object_id AND c.column_id = ic.column_id
              WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 1
              FOR XML PATH('')), 1, 1, '') AS included_columns
FROM sys.indexes AS i
WHERE i.name IN ('IX_DepartureFare_Tour', 'IX_LivePriceSnapshot_Occupancy');
GO
