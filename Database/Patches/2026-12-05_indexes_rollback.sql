/*
    Rollback for 2026-12-05_indexes_deploy.sql: puts the two index definitions back as they
    were on STPL_Pricing on 5 Dec 2026. (The rebuilds and statistics refresh in that script
    change no definitions and need no rollback.)
*/
USE STPL_Pricing;
GO

CREATE NONCLUSTERED INDEX IX_DepartureFare_Tour
    ON intlgit.DepartureFare (TourId)
    INCLUDE (TourDepartureId, FareBandId, Amount)
    WITH (DROP_EXISTING = ON);
GO

IF EXISTS (SELECT 1 FROM sys.indexes
           WHERE object_id = OBJECT_ID('intlgit.LivePriceSnapshot') AND name = 'IX_LivePriceSnapshot_Occupancy')
    DROP INDEX IX_LivePriceSnapshot_Occupancy ON intlgit.LivePriceSnapshot;
GO
