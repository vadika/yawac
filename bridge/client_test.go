package bridge

import (
	"context"
	"os"
	"path/filepath"
	"testing"

	"go.mau.fi/whatsmeow/proto/waCompanionReg"
	"google.golang.org/protobuf/proto"
)

func TestDesktopHistoryRegistration(t *testing.T) {
	c, err := NewClient(filepath.Join(t.TempDir(), "pair.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	payload := c.wa.Store.GetClientPayload().GetDevicePairingData()
	var props waCompanionReg.DeviceProps
	if err := proto.Unmarshal(payload.GetDeviceProps(), &props); err != nil {
		t.Fatal(err)
	}
	if props.GetPlatformType() != waCompanionReg.DeviceProps_DESKTOP || !props.GetRequireFullSync() {
		t.Fatalf("unexpected pairing profile: %s, full sync %t", props.GetPlatformType(), props.GetRequireFullSync())
	}
}

func TestNewClientCreatesStore(t *testing.T) {
	dir := t.TempDir()
	c, err := NewClient(filepath.Join(dir, "yawac.db"))
	if err != nil {
		t.Fatalf("NewClient: %v", err)
	}
	if c == nil {
		t.Fatal("NewClient returned nil client")
	}
	defer c.Close()

	if _, err := os.Stat(filepath.Join(dir, "yawac.db")); err != nil {
		t.Fatalf("expected db file: %v", err)
	}
}

func TestCloseReleasesDeviceStore(t *testing.T) {
	c, err := NewClient(filepath.Join(t.TempDir(), "device.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	db := c.container
	c.Close()
	c.Close()
	if _, err := db.GetAllDevices(context.Background()); err == nil {
		t.Fatal("device store still open after shutdown")
	}
}
