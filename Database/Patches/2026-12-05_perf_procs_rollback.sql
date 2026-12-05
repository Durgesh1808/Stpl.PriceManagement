/*
    Rollback for deploy_perf_procs.sql: puts back the versions that were live on STPL_Pricing
    on 5 Dec 2026 (read from the server before the change).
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
        Counted over the whole departure, not the cell, because a departure is
        the unit tech support ticks off and the website table prices one date
        at once. One blank occupancy holds all six - there is no half a
        departure to send, the same consequence a fare query carries.

        A window function rather than a second call to the matrix: the function
        is the most expensive thing in this procedure and reading it twice to
        ask one question about it is how a page starts timing out.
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
        FROM intlgit.fn_PriceMatrix(@TourId, @Fares) AS m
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
    FROM matrix AS pm
    WHERE EXISTS
    (
        SELECT 1 FROM matrix AS sibling
        WHERE sibling.TourDepartureId = pm.TourDepartureId AND sibling.HasChanged = 1
    )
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
        h.Code AS HubCode,
        h.Name AS HubName,
        td.DepartureDate,
        BlankCount = COUNT(*),
        CalculatedTotal = SUM(m.CalculatedPrice)
    FROM intlgit.fn_PriceMatrix(@TourId, @Fares) AS m
        INNER JOIN intlgit.TourDeparture AS td ON td.TourDepartureId = m.TourDepartureId
        INNER JOIN intlgit.TourHub AS th ON th.TourHubId = td.TourHubId
        INNER JOIN intlgit.Hub AS h ON h.HubId = th.HubId
    WHERE th.TourId = @TourId
      AND m.HubIsActive = 1
      AND m.DepartureIsActive = 1
      AND m.IsQueried = 0
      AND m.HasFare = 1
      AND m.PublishedPrice IS NULL
    GROUP BY h.Code, h.Name, td.DepartureDate
    ORDER BY h.Code, td.DepartureDate;
END
GO

CREATE OR ALTER PROCEDURE [intlgit].[usp_GetTourList]
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @Fares intlgit.ResolvedFareList;
    INSERT INTO @Fares (TourDepartureId, FareBandId, Amount, PreviousAmount)
    EXEC intlgit.usp_GetAllFares;

    DECLARE @Changes TABLE (TourId INT NOT NULL PRIMARY KEY, ChangedRows INT NOT NULL);

    INSERT INTO @Changes (TourId, ChangedRows)
    SELECT changed.TourId, COUNT(*)
    FROM
    (
        SELECT DISTINCT r.TourId, r.TourDepartureId
        FROM
        (
            SELECT
                m.TourId, m.TourDepartureId, m.HasFare, m.IsNewToSite,
                m.PublishedPrice, m.BaselinePrice,
                BlanksOnDeparture = COUNT(CASE WHEN m.PublishedPrice IS NULL THEN 1 END)
                    OVER (PARTITION BY m.TourDepartureId)
            FROM intlgit.fn_PriceMatrix(NULL, @Fares) AS m
            WHERE m.HubIsActive = 1 AND m.DepartureIsActive = 1
              AND m.IsQueried = 0
        ) AS r
        WHERE r.BlanksOnDeparture = 0
          AND r.HasFare = 1
          AND (r.IsNewToSite = 1 OR r.PublishedPrice <> r.BaselinePrice)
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
        FROM intlgit.fn_PriceMatrix(NULL, @Fares) AS m
        WHERE m.HubIsActive = 1
          AND m.DepartureIsActive = 1
          AND m.IsQueried = 0
          AND m.HasFare = 1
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
