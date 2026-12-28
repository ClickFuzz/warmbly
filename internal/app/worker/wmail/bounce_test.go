package wmail

import (
	"testing"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/models"
)

// Realistic Gmail "Delivery incomplete" notification: prose + RFC 3464 machine-
// readable delivery-status part with Action: delayed and 4.x.x status.
// Real Gmail NDRs (multipart/report) include both a human-readable prose section
// and a machine-readable message/delivery-status part; the worker concatenates
// all text parts into one body string.
const gmailDeliveryIncomplete = `Delivery incomplete

There was a temporary problem delivering your message to
bounce-target@example.com. Gmail will retry for 47 more hours.
The response was:

454 4.7.1 <bounce-target@example.com>: Relay access denied; from=<sender@domain.com>

Final-Recipient: rfc822; bounce-target@example.com
Action: delayed
Status: 4.4.1
Diagnostic-Code: smtp; 454 4.7.1 Relay access denied

----- Original message -----

MIME-Version: 1.0
Date: Mon, 01 Jan 2024 12:00:00 +0000
Message-ID: <camp-transient-001@domain.com>
From: sender@domain.com
To: bounce-target@example.com
Subject: Hi there
`

// Gmail "Message not delivered" — permanent 5.x.x failure with RFC 3464 fields.
const gmailMessageNotDelivered = `Message not delivered

Your message wasn't delivered to bounce-target@example.com because the address
couldn't be found, or is unable to receive mail.

The response from the remote server was:
550 5.1.1 The email account that you tried to reach does not exist.

Final-Recipient: rfc822; bounce-target@example.com
Action: failed
Status: 5.1.1
Diagnostic-Code: smtp; 550 5.1.1 The email account does not exist

----- Original message -----

MIME-Version: 1.0
Message-ID: <camp-permanent-002@domain.com>
From: sender@domain.com
To: bounce-target@example.com
Subject: Hi there
`

// A delayed DSN (Action: delayed, 4.x.x status) from an RFC 3464-compliant server.
const dsnDelayed = `This is the mail system at host mail.example.com.

Your message could not be delivered for more than 2 hours.
The server will keep trying to deliver it.

Final-Recipient: rfc822; delayed@example.com
Action: delayed
Status: 4.4.1
Diagnostic-Code: smtp; 454 4.7.1 Relay access denied

--- Original message headers ---
Message-ID: <camp-delayed-003@domain.com>
From: sender@domain.com
`

func newBounceWMail() *WMail {
	return &WMail{UserID: uuid.New(), ID: uuid.New()}
}

func bounceMsg(subject, body string, flags ...string) *models.EmailMessageData {
	return &models.EmailMessageData{
		Subject:   subject,
		BodyPlain: body,
		Flags:     flags,
	}
}

// TestBounceReportEmitsTransientNDR verifies that a Gmail "Delivery incomplete"
// (4.x.x) notification is emitted as a bounce event. Before this fix, the
// !report.Permanent gate silently dropped all transient NDRs, leaving the lead
// unprotected while Gmail retried — the root cause of Risk #1.
func TestBounceReportEmitsTransientNDR(t *testing.T) {
	w := newBounceWMail()
	ev := w.bounceReport(bounceMsg(
		"Delivery incomplete",
		gmailDeliveryIncomplete,
		"Content-Type:multipart/report; report-type=delivery-status",
	))
	if ev == nil {
		t.Fatal("transient NDR emitted nil; expected a bounce event for hold")
	}
	if ev.OriginalMessageID != "camp-transient-001@domain.com" {
		t.Errorf("OriginalMessageID = %q, want %q", ev.OriginalMessageID, "camp-transient-001@domain.com")
	}
}

// TestBounceReportEmitsPermanentNDR confirms that permanent 5.x.x NDRs still
// produce an event after the transient-NDR change.
func TestBounceReportEmitsPermanentNDR(t *testing.T) {
	w := newBounceWMail()
	ev := w.bounceReport(bounceMsg(
		"Message not delivered",
		gmailMessageNotDelivered,
		"Content-Type:multipart/report; report-type=delivery-status",
	))
	if ev == nil {
		t.Fatal("permanent NDR emitted nil; expected a bounce event")
	}
	if ev.OriginalMessageID != "camp-permanent-002@domain.com" {
		t.Errorf("OriginalMessageID = %q, want %q", ev.OriginalMessageID, "camp-permanent-002@domain.com")
	}
}

// TestBounceReportEmitsDelayedDSN verifies that an RFC 3464 delayed DSN
// (Action: delayed with 4.x.x status) is emitted so the consumer can hold the lead.
func TestBounceReportEmitsDelayedDSN(t *testing.T) {
	w := newBounceWMail()
	ev := w.bounceReport(bounceMsg(
		"Delivery Status Notification (Delay)",
		dsnDelayed,
		"Content-Type:multipart/report; report-type=delivery-status",
	))
	if ev == nil {
		t.Fatal("delayed DSN emitted nil; expected a bounce event for hold")
	}
	if ev.OriginalMessageID != "camp-delayed-003@domain.com" {
		t.Errorf("OriginalMessageID = %q, want %q", ev.OriginalMessageID, "camp-delayed-003@domain.com")
	}
}

// TestBounceReportDropsOrdinaryMail confirms that ordinary replies are still
// dropped and not mistaken for bounce events.
func TestBounceReportDropsOrdinaryMail(t *testing.T) {
	w := newBounceWMail()
	ev := w.bounceReport(bounceMsg("Re: Hi there", "Sounds good, let's connect Tuesday."))
	if ev != nil {
		t.Errorf("ordinary reply produced a bounce event: %+v", ev)
	}
}

// TestBounceReportDropsNDRWithoutOriginalID covers the case where the NDR body
// does not contain the original Message-ID and InReplyTo is also empty. Without
// an ID to route against, there is nothing to hold, so the event is nil.
func TestBounceReportDropsNDRWithoutOriginalID(t *testing.T) {
	w := newBounceWMail()
	noIDBody := `Delivery incomplete

454 4.7.1 Relay access denied

----- Original message -----
From: sender@domain.com
`
	ev := w.bounceReport(bounceMsg(
		"Delivery incomplete",
		noIDBody,
		"Content-Type:multipart/report; report-type=delivery-status",
	))
	if ev != nil {
		t.Errorf("NDR without original id produced an event: %+v", ev)
	}
}
