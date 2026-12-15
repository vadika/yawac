package bridge

import (
	"sync"
	"testing"
	"time"
)

type recSink struct {
	mu     sync.Mutex
	events []recEvent
	ch     chan struct{}
}
type recEvent struct{ kind, payload string }

func newRecSink() *recSink { return &recSink{ch: make(chan struct{}, 16)} }

func (r *recSink) OnEvent(kind, payload string) {
	r.mu.Lock()
	r.events = append(r.events, recEvent{kind, payload})
	r.mu.Unlock()
	select {
	case r.ch <- struct{}{}:
	default:
	}
}

func (r *recSink) wait(t *testing.T, kind string, d time.Duration) recEvent {
	t.Helper()
	deadline := time.After(d)
	for {
		r.mu.Lock()
		for i, e := range r.events {
			if e.kind == kind {
				r.events = append(r.events[:i], r.events[i+1:]...)
				r.mu.Unlock()
				return e
			}
		}
		r.mu.Unlock()
		// Wakeups are coalesced and may have been consumed while waiting
		// for another kind. Always check buffered events before blocking.
		select {
		case <-r.ch:
		case <-deadline:
			t.Fatalf("timeout waiting for %s", kind)
		}
	}
}

func TestRecSinkWaitFindsBufferedEventWithoutWakeup(t *testing.T) {
	sink := newRecSink()
	sink.OnEvent("HistoryConversation", "metadata")
	<-sink.ch // A waiter for a different kind already consumed this wakeup.
	sink.OnEvent("Message", "message")
	if event := sink.wait(t, "Message", time.Second); event.payload != "message" {
		t.Fatalf("unexpected message: %+v", event)
	}
	select {
	case <-sink.ch:
	default:
	}
	if event := sink.wait(t, "HistoryConversation", time.Second); event.payload != "metadata" {
		t.Fatalf("unexpected metadata: %+v", event)
	}
}

func TestDispatchConnectedEvent(t *testing.T) {
	c, err := NewClient(t.TempDir() + "/x.db")
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()

	sink := newRecSink()
	c.SetEventSink(sink)
	c.dispatch("Connected", `{"hello":"world"}`)
	e := sink.wait(t, "Connected", time.Second)
	if e.payload != `{"hello":"world"}` {
		t.Fatalf("payload = %q", e.payload)
	}
}

type blockingEventSink struct {
	entered chan string
	release chan struct{}
}

func (s *blockingEventSink) OnEvent(kind, payload string) {
	s.entered <- payload
	<-s.release
}

func TestDispatchSerializesAndBackpressuresProducers(t *testing.T) {
	sink := &blockingEventSink{make(chan string, 2), make(chan struct{})}
	defer close(sink.release)
	c := &Client{}
	c.SetEventSink(sink)
	done := make(chan struct{})
	go func() {
		c.dispatch("Message", "first")
		c.dispatch("Message", "second")
		close(done)
	}()
	for _, want := range []string{"first", "second"} {
		select {
		case got := <-sink.entered:
			if got != want {
				t.Fatalf("got %q, want %q", got, want)
			}
		case <-time.After(time.Second):
			t.Fatal("event did not reach sink")
		}
		select {
		case <-done:
			t.Fatal("producer returned while sink was blocked")
		case <-sink.entered:
			t.Fatal("concurrent callbacks reached the sink")
		case <-time.After(10 * time.Millisecond):
		}
		sink.release <- struct{}{}
	}
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("producer did not resume")
	}
}
