require "big"
require "./spec_helper"
require "../src/frontend"
require "../src/analysis/unused_result_analyzer"

private alias URA = CrystalVerifier::Analysis::UnusedResultAnalyzer

private def analyze_snippet(source : String, targets : Array(String) = [] of String) : Array(CIR::Diagnostic)
  tmp = File.tempname("cv_unused_result_", ".cr")
  begin
    File.write(tmp, source)
    analysis = CrystalVerifier::Frontend.analyze_closed_world(tmp)
    manifest = if targets.empty?
                 nil
               else
                 CrystalVerifier::Frontend::Manifest.new(name: "test", entrypoint: tmp, targets: targets)
               end
    mod = CrystalVerifier::Frontend::CirDumper.new(analysis, manifest: manifest).dump
    URA.new(mod).audit
  ensure
    File.delete(tmp) if File.exists?(tmp)
  end
end

describe CrystalVerifier::Analysis::UnusedResultAnalyzer do
  it "handles CH001 direct, buffered coalescing, getter, non-signal payload, checked, and tail-propagated try_send?" do
    src = <<-CR
      class Channel(T)
        def try_send?(value : T) : Bool
          true
        end

        def try_send(value : T) : Bool
          true
        end
      end

      module App
        class Signals
          @unbuf_field = Channel(Nil).new
          @unbuf_init : Channel(Nil)
          getter wakeup = Channel(Nil).new(1)
          @flag = Channel(Bool).new(1)
          @items = Channel(Int32).new(4)

          def initialize
            @unbuf_init = Channel(Nil).new
          end

          def ping_field
            @unbuf_field.try_send? nil
            1
          end

          def ping_init
            @unbuf_init.try_send? nil
            2
          end

          def ping_buffered_flag
            @flag.try_send true
            nil
          end

          def push_payload(x : Int32)
            @items.try_send(x)
            nil
          end

          def checked_calls : Bool
            if @unbuf_field.try_send? nil
              return true
            end
            while @unbuf_field.try_send? nil
              break
            end
            ok = @unbuf_field.try_send? nil
            _ = @unbuf_field.try_send? nil
            ok
          end
        end

        class Notifier
          def notify_wakeup(s : Signals)
            s.wakeup.try_send?(nil)
            s.ping_buffered_flag
            nil
          end
        end

        module Worker
          abstract def trigger
        end

        class StandardWorker
          include Worker
          @notify_ch = Channel(Nil).new

          def trigger
            @notify_ch.try_send? nil
          end
        end

        class Controller
          def run_unchecked(w : Worker)
            w.trigger
            nil
          end

          def run_checked(w : Worker) : Bool
            if w.trigger
              true
            else
              false
            end
          end
        end
      end

      s = App::Signals.new
      s.ping_field
      s.ping_init
      s.push_payload(42)
      s.checked_calls
      App::Notifier.new.notify_wakeup(s)
      w = App::StandardWorker.new
      c = App::Controller.new
      c.run_unchecked(w)
      c.run_checked(w)
      CR

    diags = analyze_snippet(src, targets: ["App*"])
    ch_diags = diags.select { |d| d.code == URA::CODE_IGNORED_TRY_SEND }

    ch_diags.size.should eq(4)
    ch_diags.all? { |d| d.severity == "error" }.should be_true
    ch_diags.any? { |d| d.message.includes?("App::Signals#ping_field") && d.message.includes?("unbuffered (capacity=0)") }.should be_true
    ch_diags.any? { |d| d.message.includes?("App::Signals#ping_init") && d.message.includes?("unbuffered (capacity=0)") }.should be_true
    ch_diags.any? { |d| d.message.includes?("App::Signals#push_payload") && d.message.includes?("buffered (capacity=4) with non-signal payload") }.should be_true
    ch_diags.any? { |d| d.message.includes?("App::Controller#run_unchecked") && d.message.includes?("App::StandardWorker#trigger") && d.message.includes?("unbuffered (capacity=0)") }.should be_true
  end

  it "handles RV001 direct and transitive mutating failure-Bool returns while exempting predicates, pure helpers, and handled calls" do
    src = <<-CR
      module App
        class Registry
          @count = 0

          def attach(ok : Bool) : Bool
            return false unless ok
            @count += 1
            true
          end

          def valid? : Bool
            return false if @count < 0
            true
          end

          def pure_check(x : Int32) : Bool
            return false if x < 0
            true
          end
        end

        class Service
          def initialize(@reg : Registry)
          end

          def attach(a : String, b : String) : Bool
            attach(!a.empty? && !b.empty?)
          end

          def attach(ok : Bool) : Bool
            @reg.attach(ok)
          end
        end

        class Caller
          def initialize(@svc : Service, @reg : Registry)
          end

          def call_bad(ok : Bool)
            @svc.attach(ok)
            @svc.attach("x", "y")
            @reg.attach(ok)
            nil
          end

          def call_good(ok : Bool) : Bool
            @reg.valid?
            @reg.pure_check(1)
            _ = @reg.attach(ok)
            ok2 = @svc.attach(ok)
            if @svc.attach(ok)
              return ok2
            end
            false
          end

          def call_tail_return(ok : Bool) : Bool
            @svc.attach(ok)
          end
        end
      end

      reg = App::Registry.new
      svc = App::Service.new(reg)
      c = App::Caller.new(svc, reg)
      c.call_bad(true)
      c.call_good(true)
      c.call_tail_return(true)
      CR

    diags = analyze_snippet(src, targets: ["App*"])
    rv_diags = diags.select { |d| d.code == URA::CODE_IGNORED_FAILURE_BOOL }

    rv_diags.size.should eq(3)
    rv_diags.all? { |d| d.severity == "warning" }.should be_true
    rv_diags.any? { |d| d.message.includes?("App::Service#attach@1") && d.message.includes?("call_bad") }.should be_true
    rv_diags.any? { |d| d.message.includes?("App::Service#attach`") && d.message.includes?("call_bad") }.should be_true
    rv_diags.any? { |d| d.message.includes?("App::Registry#attach") && d.message.includes?("call_bad") }.should be_true
  end

  it "emits RV002_EMPTY_RESCUE for empty bare or Exception rescues while ignoring narrow typed rescues" do
    src = <<-CR
      module App
        class Worker
          def empty_bare
            begin
              1
            rescue
            end
          end

          def empty_broad
            begin
              1
            rescue ex : Exception
            end
          end

          def empty_narrow
            begin
              1
            rescue KeyError
            end
          end

          def handled
            begin
              1
            rescue ex
              puts ex.message
            end
          end
        end
      end

      w = App::Worker.new
      w.empty_bare
      w.empty_broad
      w.empty_narrow
      w.handled
      CR

    diags = analyze_snippet(src, targets: ["App*"])
    er_diags = diags.select { |d| d.code == URA::CODE_EMPTY_RESCUE }
    er_diags.size.should eq(2)
    er_diags.any? { |d| d.message.includes?("App::Worker#empty_bare") }.should be_true
    er_diags.any? { |d| d.message.includes?("App::Worker#empty_broad") }.should be_true
  end

  it "flags empty-body while try_send? on unbuffered channels without flagging break/coalescing/RV001" do
    src = <<-CR
      class Channel(T)
        def try_send?(value : T) : Bool
          true
        end
      end

      module App
        class QueueBox
          @count = 0

          def pop_item : Bool
            return false if @count <= 0
            @count -= 1
            true
          end
        end

        class Dispatcher
          @handoff = Channel(Int32).new
          @wake = Channel(Nil).new(1)
          @box = QueueBox.new

          def bad_empty_while(item : Int32)
            while @handoff.try_send? item
            end
          end

          def ok_break_while(item : Int32)
            while @handoff.try_send? item
              break
            end
          end

          def ok_coalescing_while
            while @wake.try_send? nil
            end
          end

          def ok_pop_loop
            while @box.pop_item
            end
          end
        end
      end

      d = App::Dispatcher.new
      d.bad_empty_while(1)
      d.ok_break_while(1)
      d.ok_coalescing_while
      d.ok_pop_loop
      CR

    diags = analyze_snippet(src, targets: ["App*"])
    ch_diags = diags.select { |d| d.code == URA::CODE_IGNORED_TRY_SEND }
    rv_diags = diags.select { |d| d.code == URA::CODE_IGNORED_FAILURE_BOOL }

    ch_diags.size.should eq(1)
    ch_diags.first.message.should contain("App::Dispatcher#bad_empty_while")
    ch_diags.first.message.should contain("unbuffered (capacity=0)")
    rv_diags.should be_empty
  end
end
