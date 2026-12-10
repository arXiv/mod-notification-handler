"""builds email to moderators about a new submission available

    ** warnings, if any **

    Submission: submit/submit_id check link
    Submitted at: Submit_timestamp by Submitter_Name
    Title
    Authors (truncated)
    Categories
    System proposed primary
    Status
    Comments / Journal ref / DOI, each only when the submission has one
    Abstract
"""
import html
from typing import Optional

from arxiv.submission.statuses import STATUS_NAMES

from app.new_subs.submission import NewSubmission
from app.shared.templates import Rendered, check_submission_url
from app.shared.utils.formatting import fmt_time, one_line, truncate_authors


def format_warnings(sub: NewSubmission) -> Rendered:
    """the things a moderator should see before anything else. empty when there are none"""
    FIRST_TIME_WARNING = "Note: First submission from this submitter"
    FLAGGED_WARNING = "Warning: This submitter is flagged"
    assert sub.submitter_data is not None #for the type checker. process_new_submission fills it in
    warnings = []
    if sub.submitter_data.first_time_submitter:
        warnings.append(FIRST_TIME_WARNING)
    if sub.submitter_data.is_suspect:
        warnings.append(FLAGGED_WARNING)
    if not warnings:
        return Rendered("", "")

    text = "".join(f"** {warning} **\n" for warning in warnings) + "\n"
    html_out = "".join(f"<p><b>** {warning} **</b></p>\n" for warning in warnings)
    return Rendered(text, html_out)


def format_header(sub: NewSubmission) -> Rendered:
    """when it arrived and who sent it. the time is left out when there isn't one"""
    submitter = sub.submitter_name or f"user {sub.submitter_id}"

    if sub.submit_time:
        when = fmt_time(sub.submit_time)
        return Rendered(
            f"Submitted at: {when} by {submitter}",
            f"<b>Submitted at:</b> {when} by {html.escape(submitter)}",
        )
    return Rendered(f"Submitted by: {submitter}", f"<b>Submitted by:</b> {html.escape(submitter)}")


def _line(label: str, value: Optional[str]) -> Rendered:
    """one labelled line, empty when the submission has no value for it"""
    if not value:
        return Rendered("", "")
    value = one_line(value) #a line break would break the indented layout
    return Rendered(f"  {label}: {value}\n", f"<b>{label}:</b> {html.escape(value)}")


def _block(lines: list[Rendered]) -> Rendered:
    """a run of labelled lines, set apart from the block above it. empty when no line has a value"""
    lines = [line for line in lines if line.text]
    if not lines:
        return Rendered("", "")
    return Rendered(
        "\n" + "".join(line.text for line in lines),
        "<p>" + "<br>\n".join(line.html for line in lines) + "</p>\n",
    )


def render_submission(sub: NewSubmission) -> Rendered:
    """the whole body of one initial moderator email, as (text, html)"""

    #collect needed data
    warn_text, warn_html = format_warnings(sub)
    header_text, header_html = format_header(sub)
    title = one_line(sub.title or "(no title)")
    authors = truncate_authors(one_line(sub.authors)) if sub.authors else "(no authors)"
    check_url = check_submission_url(sub.submission_id)

    system_text, system_html = _block([
        _line("Categories", sub.submission_categories),
        _line("System proposed primary", sub.system_proposed_primary),
        _line("Status", STATUS_NAMES.get(sub.status, str(sub.status))),
    ])
    details_text, details_html = _block([
        _line("Comments", sub.comments),
        _line("Journal ref", sub.journal_ref),
        _line("DOI", sub.doi),
    ])

    # fill in templates
    text = (
        f"{warn_text}"
        f"Submission: submit/{sub.submission_id} {check_url}\n"
        f"{header_text}\n"
        f"\n"
        f"Title: {title}\n"
        f"Author(s): {authors}\n"
        f"{system_text}"
        f"{details_text}"
    )

    html_out = (
        f"{warn_html}"
        f"<p><b>Submission:</b> submit/{sub.submission_id} <a href=\"{check_url}\">{check_url}</a><br>\n"
        f"{header_html}</p>\n"
        f"<p><b>Title:</b> {html.escape(title)}<br>\n"
        f"<b>Author(s):</b> {html.escape(authors)}</p>\n"
        f"{system_html}"
        f"{details_html}"
    )

    if sub.abstract:
        text += f"\nAbstract:\n{sub.abstract}\n"
        html_out += f"<p><b>Abstract:</b><br>\n{html.escape(sub.abstract)}</p>\n"

    return Rendered(text, html_out)
