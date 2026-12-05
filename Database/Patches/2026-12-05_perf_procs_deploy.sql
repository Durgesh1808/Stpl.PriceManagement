/*
    Performance fix - deploy to STPL_Pricing (and any other copy of the pricing database).

      intlgit.usp_GetPendingChanges  Revision page: 30-72 s -> under 0.4 s. Price matrix computed
                                     once, for the one tour, instead of three times over every tour.
      intlgit.usp_GetTourList        Products page: about 1.9 s -> about 1.4 s. Price matrix computed
                                     once instead of twice; cheaper fare copy and change count.

    Both return exactly the same rows as the versions they replace (checked side by side on
    STPL_Pricing: 4 tours for usp_GetPendingChanges, all 89 tours for usp_GetTourList).
    No table, index, type or function changes. Rollback: rollback_perf_procs.sql.
*/
USE STPL_Pricing;
GO
CREATE OR ALTER PROCEDURE intlgit.usp_GetPendingChanges
    @TourCode VARCHAR(10)
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @TourId INT;
    SELECT @TourId = t.TourId FROM intlgit.Tour AS t WHERE t.Code = @TourCode;

    IF @TourId IS NULL
        THROW 50001, 'Unknown tour code.', 1;

    DECLARE @Fares intlgit.ResolvedFareList;
    INSERT INTO @Fares (TourDepartureId, FareBandId, Amount, PreviousAmount)
    EXEC intlgit.usp_GetFares @TourId = @TourId;

    /*
        The price matrix for this tour, computed ONCE.

        It used to be read straight from fn_PriceMatrix three times over: once
        for the change list, once more inside the "does any sibling cell on the
        departure change?" test (a CTE referenced twice is evaluated twice), and
        once for the unpriced list. @TourId is a local variable, so the
        function's (@TourId IS NULL OR th.TourId = @TourId) could not be
        narrowed to one tour either, and each read went through every departure
        in the database. On a full database that took close to a minute and
        timed the Revision page out.

        Materialised into a temp table with OPTION (RECOMPILE), so the optimiser
        sees the actual @TourId, seeks to this tour's hubs, and everything below
        reads a few hundred rows instead of re-running the formula.
    */
    SELECT
        m.TourHubId, m.HubCode, m.HubName, m.HubIsActive,
        m.TourDepartureId, m.DepartureDate, m.DepartureIsActive,
        m.OccupancyCode, m.OccupancySort, m.HasFare,
        m.CalculatedPrice, m.PublishedPrice, m.StrikeThrough,
        m.LivePrice, m.BaselinePrice, m.IsNewToSite, m.HasCondition, m.IsQueried
    INTO #m
    FROM intlgit.fn_PriceMatrix(@TourId, @Fares) AS m
    OPTION (RECOMPILE);

    CREATE CLUSTERED INDEX IX_m ON #m (TourDepartureId);

    /*
        Counted over the whole departure, not the cell, because a departure is
        the unit tech support ticks off and the website table prices one date
        at once. One blank occupancy holds all six - there is no half a
        departure to send, the same consequence a fare query carries.
    */
    WITH raw AS
    (
        SELECT
            m.*,
            /*
                0085: a cell with no airfare counts as blank too. Missing
                fares no longer block the whole change set, so this is what
                keeps a departure that is only partly fared (say, child fare
                not in yet, with a stale typed figure behind it) out of it.
            */
            BlanksOnDeparture = COUNT(CASE WHEN m.PublishedPrice IS NULL OR m.HasFare = 0 THEN 1 END)
                OVER (PARTITION BY m.TourDepartureId)
        FROM #m AS m
        WHERE m.HubIsActive = 1
          AND m.DepartureIsActive = 1
          -- Held back. The rest of the tour can still go.
          AND m.IsQueried = 0
    ),
    matrix AS
    (
        SELECT
            r.*,
            HasChanged = CASE
                WHEN r.HasFare = 0 THEN CAST(0 AS BIT)
                WHEN r.IsNewToSite = 1 OR r.PublishedPrice <> r.BaselinePrice
                THEN CAST(1 AS BIT) ELSE CAST(0 AS BIT) END
        FROM raw AS r
        /*
            Not only for the screen's sake. A new hub has no snapshot, so
            IsNewToSite = 1 makes HasChanged = 1 whatever the price is - the
            <> comparison never runs - and the departure would leave here with
            a NULL for ChangeSetCell.PublishedPrice, which is NOT NULL, and
            take the whole change set down with it.
        */
        WHERE r.BlanksOnDeparture = 0
    ),
    flagged AS
    (
        -- "Any cell on this departure changed", as a window over the rows
        -- already in hand rather than a second pass over the matrix.
        SELECT
            x.*,
            DepartureChanged = MAX(CAST(x.HasChanged AS INT)) OVER (PARTITION BY x.TourDepartureId)
        FROM matrix AS x
    )
    SELECT
        pm.HubCode, pm.HubName, pm.DepartureDate, pm.OccupancyCode, pm.OccupancySort,
        pm.PublishedPrice, pm.StrikeThrough, pm.LivePrice, pm.BaselinePrice,
        pm.IsNewToSite, pm.HasChanged, pm.HasCondition,
        IsNewHub = CASE WHEN NOT EXISTS
        (
            SELECT 1 FROM intlgit.TourDeparture AS td
                INNER JOIN intlgit.LivePriceSnapshot AS s ON s.TourDepartureId = td.TourDepartureId
            WHERE td.TourHubId = pm.TourHubId
        ) THEN CAST(1 AS BIT) ELSE CAST(0 AS BIT) END
    FROM flagged AS pm
    WHERE pm.DepartureChanged = 1
    ORDER BY pm.TourHubId, pm.DepartureDate, pm.OccupancySort;

    -- Removals still outstanding: on the website, withdrawn, and not already sent.
    SELECT
        Kind = 'hub', HubCode = h.Code, HubName = h.Name,
        DepartureDate = CAST(NULL AS DATE),
        DepartureCount = (SELECT COUNT(*) FROM intlgit.TourDeparture AS td WHERE td.TourHubId = th.TourHubId),
        LivePrice = (
            SELECT MIN(s.Price)
            FROM intlgit.TourDeparture AS td
                INNER JOIN intlgit.LivePriceSnapshot AS s ON s.TourDepartureId = td.TourDepartureId
                INNER JOIN intlgit.Occupancy AS o ON o.OccupancyId = s.OccupancyId AND o.Code = 'twin'
            WHERE td.TourHubId = th.TourHubId
        )
    FROM intlgit.TourHub AS th
        INNER JOIN intlgit.Hub AS h ON h.HubId = th.HubId
    WHERE th.TourId = @TourId
      AND th.IsActive = 0
      AND EXISTS
      (
          SELECT 1 FROM intlgit.TourDeparture AS td
              INNER JOIN intlgit.LivePriceSnapshot AS s ON s.TourDepartureId = td.TourDepartureId
          WHERE td.TourHubId = th.TourHubId
            AND NOT EXISTS (SELECT 1 FROM intlgit.SubmittedRemoval AS sr
                            WHERE sr.TourDepartureId = td.TourDepartureId)
      )

    UNION ALL

    SELECT
        Kind = 'departure', HubCode = h.Code, HubName = h.Name,
        DepartureDate = td.DepartureDate, DepartureCount = 1,
        LivePrice = (
            SELECT s.Price FROM intlgit.LivePriceSnapshot AS s
                INNER JOIN intlgit.Occupancy AS o ON o.OccupancyId = s.OccupancyId AND o.Code = 'twin'
            WHERE s.TourDepartureId = td.TourDepartureId
        )
    FROM intlgit.TourDeparture AS td
        INNER JOIN intlgit.TourHub AS th ON th.TourHubId = td.TourHubId
        INNER JOIN intlgit.Hub AS h ON h.HubId = th.HubId
    WHERE th.TourId = @TourId
      AND th.IsActive = 1
      AND td.IsActive = 0
      AND EXISTS (SELECT 1 FROM intlgit.LivePriceSnapshot AS s WHERE s.TourDepartureId = td.TourDepartureId)
      AND NOT EXISTS (SELECT 1 FROM intlgit.SubmittedRemoval AS sr
                      WHERE sr.TourDepartureId = td.TourDepartureId)
    ORDER BY Kind, HubCode, DepartureDate;

    /*
        Third result set: what is being held back with air-ticketing.

        The exclusion above is silent by itself, and a row quietly missing from
        what you are about to submit is the kind of thing people find out about
        a week later. Every screen that shows the change list has to be able to
        say what is not in it.
    */
    SELECT
        h.Code   AS HubCode,
        h.Name   AS HubName,
        td.DepartureDate,
        fb.Code  AS FareBandCode,
        fb.Label AS FareBandLabel,
        fq.RaisedUtc,
        fq.RaisedBy,
        fq.Reason
    FROM intlgit.FareQuery AS fq
        INNER JOIN intlgit.TourDeparture AS td ON td.TourDepartureId = fq.TourDepartureId
        INNER JOIN intlgit.TourHub AS th ON th.TourHubId = td.TourHubId
        INNER JOIN intlgit.Hub AS h ON h.HubId = th.HubId
        LEFT JOIN intlgit.FareBand AS fb ON fb.FareBandId = fq.FareBandId
    WHERE th.TourId = @TourId
      AND fq.ResolvedUtc IS NULL
      AND th.IsActive = 1
      AND td.IsActive = 1
    ORDER BY h.Code, td.DepartureDate, fb.FareBandId;

    /*
        Fourth result set: held back because nobody has priced it.

        Kept apart from the queried ones rather than folded in behind a reason
        column. They read alike and are not alike: one is waiting on somebody
        else and the remedy is a phone call, the other is waiting on the person
        reading this screen and the remedy is two minutes on the grid. A single
        list would send people to chase fares that are already in.
    */
    SELECT
        m.HubCode,
        m.HubName,
        m.DepartureDate,
        BlankCount = COUNT(*),
        CalculatedTotal = SUM(m.CalculatedPrice)
    FROM #m AS m
    WHERE m.HubIsActive = 1
      AND m.DepartureIsActive = 1
      AND m.IsQueried = 0
      AND m.HasFare = 1
      AND m.PublishedPrice IS NULL
    GROUP BY m.HubCode, m.HubName, m.DepartureDate
    ORDER BY m.HubCode, m.DepartureDate;
END
GO

CREATE OR ALTER PROCEDURE intlgit.usp_GetTourList
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @Fares intlgit.ResolvedFareList;
    -- The same rows usp_GetAllFares returns, read directly: INSERT ... EXEC
    -- of a whole table costs two to three times as much as INSERT ... SELECT.
    INSERT INTO @Fares (TourDepartureId, FareBandId, Amount, PreviousAmount)
    SELECT df.TourDepartureId, df.FareBandId, df.Amount, df.PreviousAmount
    FROM intlgit.DepartureFare AS df;

    /*
        The price matrix for EVERY tour, computed once.

        It used to be read twice straight from fn_PriceMatrix - once for the
        pending counts, once more for the held counts - and each read is the
        most expensive thing in the database: every departure, times every
        occupancy, joined to fares, snapshots, overrides and confirmations.
        Read once into a temp table, only the columns the counts need, and
        OPTION (RECOMPILE) so the optimiser sees the real size of @Fares
        rather than guessing.
    */
    SELECT
        m.TourId, m.TourDepartureId, m.HubIsActive, m.DepartureIsActive,
        m.IsQueried, m.HasFare, m.IsNewToSite, m.PublishedPrice, m.BaselinePrice
    INTO #m
    FROM intlgit.fn_PriceMatrix(NULL, @Fares) AS m
    WHERE m.HubIsActive = 1
      AND m.DepartureIsActive = 1
      AND m.IsQueried = 0
    OPTION (RECOMPILE);

    CREATE CLUSTERED INDEX IX_m ON #m (TourDepartureId);

    DECLARE @Changes TABLE (TourId INT NOT NULL PRIMARY KEY, ChangedRows INT NOT NULL);

    /*
        A departure counts when none of its cells is blank and at least one
        priced cell differs from what is live or sent. One GROUP BY per
        departure rather than a window over every cell followed by DISTINCT.
    */
    INSERT INTO @Changes (TourId, ChangedRows)
    SELECT changed.TourId, COUNT(*)
    FROM
    (
        SELECT m.TourId, m.TourDepartureId
        FROM #m AS m
        GROUP BY m.TourId, m.TourDepartureId
        HAVING COUNT(CASE WHEN m.PublishedPrice IS NULL THEN 1 END) = 0
           AND COUNT(CASE WHEN m.HasFare = 1
                           AND (m.IsNewToSite = 1 OR m.PublishedPrice <> m.BaselinePrice)
                          THEN 1 END) > 0
    ) AS changed
    GROUP BY changed.TourId;

    /*
        Held departures, both reasons together.

        The products list has one number for "not going anywhere yet" and it
        would be a lie if it counted only the disputed fares. Which reason it
        is belongs to the review screen, which has room to say so.
    */
    DECLARE @Held TABLE (TourId INT NOT NULL PRIMARY KEY, Held INT NOT NULL);

    INSERT INTO @Held (TourId, Held)
    SELECT held.TourId, COUNT(DISTINCT held.TourDepartureId)
    FROM
    (
        SELECT th.TourId, fq.TourDepartureId
        FROM intlgit.FareQuery AS fq
            INNER JOIN intlgit.TourDeparture AS td ON td.TourDepartureId = fq.TourDepartureId
            INNER JOIN intlgit.TourHub AS th ON th.TourHubId = td.TourHubId
        WHERE fq.ResolvedUtc IS NULL
          AND th.IsActive = 1
          AND td.IsActive = 1

        UNION

        SELECT m.TourId, m.TourDepartureId
        FROM #m AS m
        WHERE m.HasFare = 1
          AND m.PublishedPrice IS NULL
    ) AS held
    GROUP BY held.TourId;

    DECLARE @Removals TABLE (TourId INT NOT NULL PRIMARY KEY, Removals INT NOT NULL);

    INSERT INTO @Removals (TourId, Removals)
    SELECT th.TourId,
        COUNT(DISTINCT CASE
            WHEN th.IsActive = 0 THEN CAST(th.TourHubId AS VARCHAR(20))
            ELSE 'd' + CAST(td.TourDepartureId AS VARCHAR(20))
        END)
    FROM intlgit.TourHub AS th
        INNER JOIN intlgit.TourDeparture AS td ON td.TourHubId = th.TourHubId
    WHERE (th.IsActive = 0 OR td.IsActive = 0)
      AND EXISTS (SELECT 1 FROM intlgit.LivePriceSnapshot AS s WHERE s.TourDepartureId = td.TourDepartureId)
      AND NOT EXISTS (SELECT 1 FROM intlgit.SubmittedRemoval AS sr
                      WHERE sr.TourDepartureId = td.TourDepartureId)
    GROUP BY th.TourId;

    SELECT
        t.TourId, t.Code, t.Name, t.Region, t.Duration, t.CurrentVersion, t.ModifiedUtc,
        cb.SavedUtc,
        HubCount = (SELECT COUNT(*) FROM intlgit.TourHub AS th WHERE th.TourId = t.TourId),
        DepartureCount = (
            SELECT COUNT(DISTINCT td.DepartureDate)
            FROM intlgit.TourDeparture AS td
                INNER JOIN intlgit.TourHub AS th ON th.TourHubId = td.TourHubId
            WHERE th.TourId = t.TourId
        ),
        PendingPriceRows = COALESCE(ch.ChangedRows, 0),
        PendingRemovals  = COALESCE(rm.Removals, 0),
        HeldDepartures   = COALESCE(hd.Held, 0),
        AwaitingFares = (
            SELECT COUNT(DISTINCT df.TourDepartureId)
            FROM intlgit.DepartureFare AS df
            WHERE df.TourId = t.TourId AND df.Amount IS NULL
        ),
        FareSubmittedUtc = fs.SubmittedUtc,
        /*
            0086: the hand-over to air-ticketing, so the products list can say
            "With air-ticketing" the moment the product team sends a tour
            there. An open request is closed by usp_SubmitFares.
        */
        FareRequestedUtc = (
            SELECT MAX(fr.RequestedUtc)
            FROM intlgit.FareRequest AS fr
            WHERE fr.TourId = t.TourId AND fr.ClosedUtc IS NULL
        ),
        QueriedDepartures = (
            SELECT COUNT(DISTINCT fq.TourDepartureId)
            FROM intlgit.FareQuery AS fq
                INNER JOIN intlgit.TourDeparture AS td ON td.TourDepartureId = fq.TourDepartureId
                INNER JOIN intlgit.TourHub AS th ON th.TourHubId = td.TourHubId
            WHERE th.TourId = t.TourId
              AND fq.ResolvedUtc IS NULL
              AND th.IsActive = 1
              AND td.IsActive = 1
        )
    FROM intlgit.Tour AS t
        LEFT JOIN intlgit.CostBuild AS cb ON cb.TourId = t.TourId
        LEFT JOIN @Changes AS ch ON ch.TourId = t.TourId
        LEFT JOIN @Removals AS rm ON rm.TourId = t.TourId
        LEFT JOIN @Held AS hd ON hd.TourId = t.TourId
        LEFT JOIN
        (
            SELECT s.TourId, MAX(s.SubmittedUtc) AS SubmittedUtc
            FROM intlgit.FareSubmission AS s GROUP BY s.TourId
        ) AS fs ON fs.TourId = t.TourId
    ORDER BY t.TourId;
END
GO

-- Check: both rows should say "new".
SELECT @@SERVERNAME AS server_name, DB_NAME() AS db, o.name, o.modify_date,
       CASE WHEN OBJECT_DEFINITION(o.object_id) LIKE '%INTO #m%' THEN 'new' ELSE 'old' END AS version
FROM sys.objects AS o
WHERE o.object_id IN (OBJECT_ID('intlgit.usp_GetPendingChanges'), OBJECT_ID('intlgit.usp_GetTourList'));
GO
