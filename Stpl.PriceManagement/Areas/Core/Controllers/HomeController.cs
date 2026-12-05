using System;
using System.Diagnostics;
using System.Threading.Tasks;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Diagnostics;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Logging;
using Stpl.PriceManagement.Areas.Core.ViewModels;
using Stpl.PriceManagement.Infrastructure.Web;

namespace Stpl.PriceManagement.Areas.Core.Controllers
{
    /// <summary>The root, and the page somebody lands on when something has gone wrong.</summary>
    [Area("Core")]
    public sealed class HomeController : Controller
    {
        private readonly CurrentUser _user;
        private readonly ILogger<HomeController> _logger;

        public HomeController(CurrentUser user, ILogger<HomeController> logger)
        {
            _user = user;
            _logger = logger;
        }

        /// <summary>The root has no screen of its own - each role starts elsewhere.</summary>
        // GET /
        [HttpGet]
        public IActionResult Index()
        {
            return Redirect(_user.HomePage);
        }

        /// <summary>
        /// Where failures land: an unhandled exception (outside Development), or
        /// a status code with no body (404, 403).
        /// </summary>
        /// <remarks>
        /// It never shows the exception - type names, stack traces, connection
        /// strings and SQL are internal detail. The real exception is logged
        /// with the request id shown on screen, so the two can be matched. It
        /// touches no database, deliberately: the commonest reason to be here
        /// is that the database is not answering.
        /// </remarks>
        // GET /Core/Home/Error?code=404
        [AllowAnonymous]
        [IgnoreAntiforgeryToken]
        [ResponseCache(Duration = 0, Location = ResponseCacheLocation.None, NoStore = true)]
        public IActionResult Error(int? code)
        {
            var model = new ErrorViewModel
            {
                RequestId = Activity.Current?.Id ?? HttpContext.TraceIdentifier
            };

            var feature = HttpContext.Features.Get<IExceptionHandlerPathFeature>();
            model.ReturnPath = SafeReturnPath(feature?.Path);

            if (feature?.Error != null)
            {
                Describe(model, feature.Error);

                if (feature.Error is OperationCanceledException && HttpContext.RequestAborted.IsCancellationRequested)
                {
                    // The browser went away (a reload, a closed tab) and took the
                    // request with it. Nothing failed; nobody will see this page.
                    _logger.LogInformation(
                        "Request abandoned by the client. RequestId {RequestId}, path {Path}",
                        model.RequestId,
                        feature.Path);
                }
                else
                {
                    var sql = Innermost(feature.Error) as SqlException;
                    _logger.LogError(
                        feature.Error,
                        "Unhandled error shown to a user ({Kind}, SQL error {SqlNumber}). RequestId {RequestId}, path {Path}",
                        model.FailureKind,
                        sql?.Number,
                        model.RequestId,
                        feature.Path);
                }

                return View(model);
            }

            DescribeStatusCode(model, code);
            return View(model);
        }

        /// <summary>Turns an exception into something worth reading, without naming it.</summary>
        private static Exception Innermost(Exception error)
        {
            var inner = error;
            while (inner is AggregateException aggregate && aggregate.InnerException != null)
            {
                inner = aggregate.InnerException;
            }

            return inner;
        }

        private static void Describe(ErrorViewModel model, Exception error)
        {
            var inner = Innermost(error);
            var sql = inner as SqlException;

            // Each of these is worth waiting out and trying again, but they are
            // different problems for whoever reads the log, so they are told
            // apart - "the database is not answering" for every SqlException
            // sent people looking for an outage that was really a slow query.
            if ((sql != null && sql.Number == -2) || inner is TimeoutException)
            {
                model.FailureKind = "timeout";
                model.IsServiceDown = true;
                model.Title = "This is taking longer than it should";
                model.Explanation =
                    "The pricing database took too long to answer, so this page could "
                    + "not be loaded. Nothing you have saved has been lost. "
                    + "Wait a moment and try again.";
                return;
            }

            if (sql != null && sql.Number == 1205)
            {
                model.FailureKind = "deadlock";
                model.IsServiceDown = true;
                model.Title = "Somebody else was saving at the same moment";
                model.Explanation =
                    "This page collided with another change being saved and could not be "
                    + "loaded. Nothing you have saved has been lost. Try again.";
                return;
            }

            if (sql != null && IsConnectionFailure(sql.Number))
            {
                model.FailureKind = "connection";
                model.IsServiceDown = true;
                model.Title = "The pricing database cannot be reached";
                model.Explanation =
                    "The application could not connect to the pricing database, so this "
                    + "page could not be loaded. Nothing you have saved has been lost. "
                    + "Wait a moment and try again.";
                return;
            }

            if (inner is OperationCanceledException)
            {
                model.FailureKind = "cancelled";
                model.IsServiceDown = true;
                model.Title = "This is taking longer than it should";
                model.Explanation =
                    "The page was stopped before it finished loading. Nothing you have "
                    + "saved has been lost. Try again.";
                return;
            }

            model.FailureKind = sql != null ? "database" : "application";
            model.IsServiceDown = false;
            model.Title = "Something went wrong";
            model.Explanation =
                "This page could not be shown. The problem has been recorded. "
                + "If it keeps happening, quote the reference below when you report it.";
        }

        /// <summary>
        /// SQL Server / SqlClient error numbers that mean "could not connect or
        /// log in" rather than "connected, and the query failed".
        /// </summary>
        private static bool IsConnectionFailure(int number)
        {
            switch (number)
            {
                case -1:     // connection error, server not found / not accessible
                case 2:      // network path / instance not found
                case 53:     // network path not found
                case 64:     // network name no longer available
                case 233:    // no process on the other end of the pipe
                case 10053:  // connection aborted by the host
                case 10054:  // connection reset by the remote host
                case 10060:  // connection attempt timed out
                case 10061:  // connection refused
                case 4060:   // cannot open the database
                case 18456:  // login failed
                case 18486:  // login locked out
                    return true;
                default:
                    return false;
            }
        }

        /// <summary>A status code with no exception behind it.</summary>
        private static void DescribeStatusCode(ErrorViewModel model, int? code)
        {
            switch (code)
            {
                case 404:
                    model.Title = "That page does not exist";
                    model.Explanation =
                        "The address may have been mistyped, or the thing it pointed at "
                        + "may have been removed.";
                    break;
                case 403:
                    model.Title = "That is not yours to open";
                    model.Explanation =
                        "Your role does not have access to this screen. If you think it "
                        + "should, ask whoever looks after the accounts.";
                    break;
                default:
                    model.Title = "Something went wrong";
                    model.Explanation =
                        "This page could not be shown. The problem has been recorded. "
                        + "If it keeps happening, quote the reference below when you report it.";
                    break;
            }
        }

        /// <summary>
        /// Where "try again" points: only a path within this application, and
        /// never one carrying a query string.
        /// </summary>
        private static string SafeReturnPath(string path)
        {
            if (string.IsNullOrWhiteSpace(path))
            {
                return null;
            }

            if (!path.StartsWith("/", StringComparison.Ordinal)
                || path.StartsWith("//", StringComparison.Ordinal)
                || path.Contains(":"))
            {
                return null;
            }

            var query = path.IndexOf('?');
            return query >= 0 ? path.Substring(0, query) : path;
        }
    }
}
