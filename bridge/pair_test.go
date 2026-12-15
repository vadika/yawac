package bridge

import (
	"encoding/json"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/types/events"
)

func TestPairingEmitsOnlyCurrentQRCode(t *testing.T) {
	c := &Client{}
	sink := newRecSink()
	c.SetEventSink(sink)
	c.handleWAEvent(&events.QR{Codes: []string{"first", "second"}})
	ch := make(chan whatsmeow.QRChannelItem, 1)
	ch <- whatsmeow.QRChannelItem{Event: whatsmeow.QRChannelEventCode, Code: "first"}
	close(ch)
	c.pumpQR(ch)
	if len(sink.events) != 1 || sink.events[0].kind != "QR" || sink.events[0].payload != `{"code":"first"}` {
		t.Fatal("expected a single QR event with the active code")
	}
}

func TestConnectEmitsQRWhenUnpaired(t *testing.T) {
	if testing.Short() {
		t.Skip("network test")
	}
	c, err := NewClient(t.TempDir() + "/p.db")
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()

	sink := newRecSink()
	c.SetEventSink(sink)

	if c.IsLoggedIn() {
		t.Fatal("fresh client should not be logged in")
	}
	if err := c.Connect(); err != nil {
		t.Fatalf("Connect: %v", err)
	}
	e := sink.wait(t, "QR", 15*time.Second)
	var qr struct{ Code string }
	if json.Unmarshal([]byte(e.payload), &qr) != nil || qr.Code == "" {
		t.Fatal("expected a nonempty pairing code")
	}
}
