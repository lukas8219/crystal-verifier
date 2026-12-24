require "./spec_helper"
require "file_utils"
require "../src/frontend"
require "../src/analysis/escape_analyzer"
require "../src/analysis/immutability_analyzer"
require "../src/analysis/mhp_analyzer"
require "../src/analysis/monitor_analyzer"

private def with_temp_cir_module(source : String, &)
  dir = File.tempname("cv_p5a_")
  FileUtils.mkdir_p(dir)
  path = File.join(dir, "app.cr")
  File.write(path, source)
  begin
    analysis = CrystalVerifier::Frontend.analyze_closed_world(path)
    mod = CrystalVerifier::Frontend::CirDumper.new(analysis).dump
    yield mod
  ensure
    FileUtils.rm_rf(dir)
  end
end

private def find_fn(mod : CIR::Module, id : String) : CIR::Function
  mod.functions.find { |f| f.id == id }.should_not be_nil
  mod.functions.find { |f| f.id == id }.not_nil!
end

private def collect_exprs(stmts : Array(CIR::Stmt), acc : Array(CIR::Expr)) : Nil
  stmts.each do |s|
    if c = s.cond
      collect_expr_tree(c, acc)
    end
    if e = s.expr
      collect_expr_tree(e, acc)
    end
    collect_exprs(s.body, acc)
    collect_exprs(s.else_body, acc)
    collect_exprs(s.ensure_body, acc)
  end
end

private def collect_expr_tree(expr : CIR::Expr, acc : Array(CIR::Expr)) : Nil
  acc << expr
  if t = expr.target
    collect_expr_tree(t, acc)
  end
  expr.args.each { |a| collect_expr_tree(a, acc) }
  if blk = expr.inlined_block
    collect_exprs(blk, acc)
  end
end

private def collect_stmts(stmts : Array(CIR::Stmt), acc : Array(CIR::Stmt)) : Nil
  stmts.each do |s|
    acc << s
    if c = s.cond
      collect_stmts_from_expr(c, acc)
    end
    if e = s.expr
      collect_stmts_from_expr(e, acc)
    end
    collect_stmts(s.body, acc)
    collect_stmts(s.else_body, acc)
    collect_stmts(s.ensure_body, acc)
  end
end

private def collect_stmts_from_expr(expr : CIR::Expr, acc : Array(CIR::Stmt)) : Nil
  if t = expr.target
    collect_stmts_from_expr(t, acc)
  end
  expr.args.each { |a| collect_stmts_from_expr(a, acc) }
  if blk = expr.inlined_block
    collect_stmts(blk, acc)
  end
end

describe "CirDumper P5a block & control-flow lowering" do
  it "lowers custom yielding method block into inlined_block so ImmutabilityAnalyzer sees mutation" do
    source = <<-CR
      require "set"

      class Collector
        def initialize
          @set = Set(Int32).new
        end

        def append
          yield
        end

        def run
          append { @set.add(1) }
        end
      end

      c = Collector.new
      c.run
      CR

    with_temp_cir_module(source) do |mod|
      fn = find_fn(mod, "Collector#run")
      exprs = [] of CIR::Expr
      collect_exprs(fn.body, exprs)

      append_call = exprs.find { |e| e.kind == "call" && e.name == "append" }
      append_call.should_not be_nil
      blk = append_call.not_nil!.inlined_block
      blk.should_not be_nil
      blk.not_nil!.should_not be_empty

      blk_exprs = [] of CIR::Expr
      collect_exprs(blk.not_nil!, blk_exprs)
      blk_exprs.any? { |e| e.kind == "call" && e.name == "add" }.should be_true

      imm = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod).analyze
      imm.readonly_collection?("Collector", "@set").should be_false
    end
  end

  it "lowers Time.measure block ivar write into inlined_block visible to ImmutabilityAnalyzer and MhpAnalyzer" do
    source = <<-CR
      require "time"

      class Timer
        def initialize
          @count = 0
        end

        def run
          Time.measure { @count = 1 }
        end

        def run_async
          spawn { @count = 2 }
        end
      end

      t = Timer.new
      t.run
      t.run_async
      CR

    with_temp_cir_module(source) do |mod|
      fn = find_fn(mod, "Timer#run")
      exprs = [] of CIR::Expr
      collect_exprs(fn.body, exprs)

      measure_call = exprs.find { |e| e.kind == "call" && e.name == "measure" }
      measure_call.should_not be_nil
      blk = measure_call.not_nil!.inlined_block
      blk.should_not be_nil

      blk_stmts = [] of CIR::Stmt
      collect_stmts(blk.not_nil!, blk_stmts)
      blk_stmts.any? { |s| s.kind.in?("assign", "ivar_assign") && s.target == "@count" }.should be_true

      imm = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod).analyze
      imm.effectively_immutable?("Timer", "@count").should be_false

      escape = CrystalVerifier::Analysis::EscapeAnalyzer.new(mod).analyze
      mhp = CrystalVerifier::Analysis::MhpAnalyzer.new(mod, escape).analyze
      mhp.may_race_ivar?("Timer", "@count").should be_true
    end
  end

  it "lowers expression-position synchronize into inlined sync stmt and reports 0 MT007" do
    source = <<-CR
      require "mutex"

      class GuardedBox
        def initialize
          @lock = Mutex.new
          @guarded = 0
        end

        def read_guarded : Int32
          x = @lock.synchronize { @guarded }
          x
        end
      end

      b = GuardedBox.new
      b.read_guarded
      CR

    with_temp_cir_module(source) do |mod|
      fn = find_fn(mod, "GuardedBox#read_guarded")
      fn.guarded_locks.should contain("@lock")
      fn.effects.should contain(CIR::Effect::SharedMut)

      assign_stmt = fn.body.find { |s| s.kind == "assign" && s.target == "x" }
      assign_stmt.should_not be_nil
      sync_expr = assign_stmt.not_nil!.expr
      sync_expr.should_not be_nil
      sync_expr.not_nil!.kind.should eq("call")
      sync_expr.not_nil!.name.should eq("synchronize")

      inlined = sync_expr.not_nil!.inlined_block
      inlined.should_not be_nil
      inlined.not_nil!.size.should eq(1)
      inlined.not_nil!.first.kind.should eq("sync")
      inlined.not_nil!.first.lock_name.should eq("@lock")

      monitor = CrystalVerifier::Analysis::MonitorAnalyzer.new(
        mod,
        guarded_by: {"GuardedBox#@guarded" => "@lock"},
      )
      diags = monitor.check_guarded_fields
      mt007 = diags.select { |d| d.code.starts_with?("MT007") }
      mt007.should be_empty
    end
  end

  it "lowers unless, case, &&, ||, !, expression-position if/unless, and multi-assign cleanly" do
    source = <<-CR
      class ControlFlow
        def initialize
          @val = 0
        end

        def test_unless(a : Bool)
          unless a
            @val = 1
          else
            @val = 2
          end
        end

        def test_case(x : Int32)
          case x
          when 1, 2
            @val = 10
          when 3
            @val = 20
          else
            @val = 30
          end
        end

        def test_case_condless(a : Bool, b : Bool)
          case
          when a
            @val = 40
          when b
            @val = 50
          else
            @val = 60
          end
        end

        def test_bool_ops(a : Bool, b : Bool) : Bool
          (!a && b) || (a && !b)
        end

        def test_expr_if(a : Bool) : Int32
          x = if a
                100
              else
                200
              end
          x
        end

        def test_expr_unless(a : Bool) : Int32
          x = unless a
                1
              else
                2
              end
          x
        end

        def test_expr_if_no_else(a : Bool)
          x = if a
                10
              end
          x
        end

        def test_multi_assign
          a, @val = 7, 8
          a
        end
      end

      cf = ControlFlow.new
      cf.test_unless(true)
      cf.test_case(1)
      cf.test_case_condless(true, false)
      cf.test_bool_ops(true, false)
      cf.test_expr_if(true)
      cf.test_expr_unless(false)
      cf.test_expr_if_no_else(true)
      cf.test_multi_assign
      CR

    with_temp_cir_module(source) do |mod|
      # unless statement (Crystal 1.22.3 semantic pass normalizes `unless a; 1; else; 2`
      # into `if a; 2; else; 1`; CirDumper also handles raw Crystal::Unless nodes)
      unless_fn = find_fn(mod, "ControlFlow#test_unless")
      if_stmt = unless_fn.body.find { |s| s.kind == "if" }
      if_stmt.should_not be_nil
      if_stmt.not_nil!.cond.not_nil!.name.should eq("a")
      if_stmt.not_nil!.body.first.expr.not_nil!.value.not_nil!.as_s.should eq("2")
      if_stmt.not_nil!.else_body.first.expr.not_nil!.value.not_nil!.as_s.should eq("1")

      # case with cond
      case_fn = find_fn(mod, "ControlFlow#test_case")
      case_if = case_fn.body.find { |s| s.kind == "if" }
      case_if.should_not be_nil
      case_if.not_nil!.cond.not_nil!.op.should eq(CIR::PrimOp::BoolOr)
      case_if.not_nil!.cond.not_nil!.args.first.op.should eq(CIR::PrimOp::Eq)
      nested_if = case_if.not_nil!.else_body.find { |s| s.kind == "if" }
      nested_if.should_not be_nil
      nested_if.not_nil!.else_body.should_not be_empty

      # case without cond
      case_condless_fn = find_fn(mod, "ControlFlow#test_case_condless")
      cc_if = case_condless_fn.body.find { |s| s.kind == "if" }
      cc_if.should_not be_nil
      cc_if.not_nil!.cond.not_nil!.kind.should eq("var")
      cc_if.not_nil!.cond.not_nil!.name.should eq("a")
      cc_nested = cc_if.not_nil!.else_body.find { |s| s.kind == "if" }
      cc_nested.should_not be_nil
      cc_nested.not_nil!.cond.not_nil!.name.should eq("b")

      # boolean ops &&, ||, !
      bool_fn = find_fn(mod, "ControlFlow#test_bool_ops")
      bool_exprs = [] of CIR::Expr
      collect_exprs(bool_fn.body, bool_exprs)
      ops = bool_exprs.compact_map(&.op)
      ops.should contain(CIR::PrimOp::BoolOr)
      ops.should contain(CIR::PrimOp::BoolAnd)
      ops.should contain(CIR::PrimOp::BoolNot)

      # expression-position if
      eif_fn = find_fn(mod, "ControlFlow#test_expr_if")
      eif_assign = eif_fn.body.find { |s| s.kind == "assign" && s.target == "x" }
      eif_assign.should_not be_nil
      eif_expr = eif_assign.not_nil!.expr.not_nil!
      eif_expr.kind.should eq("if")
      eif_expr.target.should_not be_nil
      eif_expr.args.size.should eq(2)

      # expression-position unless (normalized to if with swapped branches by semantic pass)
      eunless_fn = find_fn(mod, "ControlFlow#test_expr_unless")
      eunless_assign = eunless_fn.body.find { |s| s.kind == "assign" && s.target == "x" }
      eunless_assign.should_not be_nil
      eunless_expr = eunless_assign.not_nil!.expr.not_nil!
      eunless_expr.kind.should eq("if")
      eunless_expr.target.not_nil!.name.should eq("a")
      eunless_expr.args.size.should eq(2)
      eunless_expr.args[0].value.not_nil!.as_s.should eq("2")
      eunless_expr.args[1].value.not_nil!.as_s.should eq("1")

      # expression-position if without else handles Nop cleanly
      eif_nil_fn = find_fn(mod, "ControlFlow#test_expr_if_no_else")
      eif_nil_assign = eif_nil_fn.body.find { |s| s.kind == "assign" && s.target == "x" }
      eif_nil_assign.should_not be_nil
      eif_nil_assign.not_nil!.expr.not_nil!.args.last.kind.should eq("lit_nil")

      # multi-assign
      ma_fn = find_fn(mod, "ControlFlow#test_multi_assign")
      ma_fn.body.any? { |s| s.kind == "assign" && s.target == "a" }.should be_true
      ma_fn.body.any? { |s| s.kind == "ivar_assign" && s.target == "@val" }.should be_true
      ma_fn.effects.should contain(CIR::Effect::LocalMut)
    end
  end

  it "lowers rescue body mutations into try_ensure else_body" do
    source = <<-CR
      class Rescuer
        def initialize
          @failed = false
          @ok = true
        end

        def attempt(should_fail : Bool)
          begin
            raise "boom" if should_fail
          rescue ex
            @failed = true
          end
        end
      end

      r = Rescuer.new
      r.attempt(true)
      CR

    with_temp_cir_module(source) do |mod|
      fn = find_fn(mod, "Rescuer#attempt")
      stmts = [] of CIR::Stmt
      collect_stmts(fn.body, stmts)

      try_stmt = stmts.find { |s| s.kind == "try_ensure" }
      try_stmt.should_not be_nil
      try_stmt.not_nil!.else_body.should_not be_empty
      else_stmts = [] of CIR::Stmt
      collect_stmts(try_stmt.not_nil!.else_body, else_stmts)
      else_stmts.any? { |s| s.kind.in?("assign", "ivar_assign") && s.target == "@failed" }.should be_true

      imm = CrystalVerifier::Analysis::ImmutabilityAnalyzer.new(mod).analyze
      imm.effectively_immutable?("Rescuer", "@failed").should be_false
      imm.effectively_immutable?("Rescuer", "@ok").should be_true
    end
  end

  it "treats spawn inside multi-yielding call blocks (each/times) as multi-instance in MhpAnalyzer" do
    source = <<-CR
      class LoopSpawner
        def initialize
          @a = 0
        end

        def run
          3.times do
            spawn { @a = 1 }
          end
        end
      end

      s = LoopSpawner.new
      s.run
      CR

    with_temp_cir_module(source) do |mod|
      escape = CrystalVerifier::Analysis::EscapeAnalyzer.new(mod).analyze
      mhp = CrystalVerifier::Analysis::MhpAnalyzer.new(mod, escape).analyze
      mhp.may_race_ivar?("LoopSpawner", "@a").should be_true
    end
  end

  it "escapes ivars returned via expression-position if or block in MhpAnalyzer" do
    source = <<-CR
      class ConditionalEscape
        def initialize
          @map = Hash(String, Int32).new
          @block_map = Hash(String, Int32).new
          @control = Hash(String, Int32).new
        end

        def maybe_map(flag : Bool)
          return (flag ? @map : nil)
        end

        def block_map(flag : Bool)
          return (
            flag
            @block_map
          )
        end

        def read_control
          @control.size
        end
      end

      c = ConditionalEscape.new
      c.maybe_map(true)
      c.block_map(true)
      c.read_control
      CR

    with_temp_cir_module(source) do |mod|
      escape = CrystalVerifier::Analysis::EscapeAnalyzer.new(mod).analyze
      mhp = CrystalVerifier::Analysis::MhpAnalyzer.new(mod, escape).analyze
      mhp.may_race_ivar?("ConditionalEscape", "@map").should be_true
      mhp.may_race_ivar?("ConditionalEscape", "@block_map").should be_true
      mhp.may_race_ivar?("ConditionalEscape", "@control").should be_false
    end
  end

  it "emits unlock VCs for rescue (try_ensure else_body) paths inside sync in MonitorAnalyzer" do
    source = <<-CR
      require "mutex"

      class GuardedRescue
        def initialize
          @lock = Mutex.new
          @count = 0
        end

        def update(fail_now : Bool)
          @lock.synchronize do
            begin
              raise "err" if fail_now
              @count = 1
            rescue
              @count = -1
            end
          end
        end
      end

      g = GuardedRescue.new
      g.update(true)
      CR

    with_temp_cir_module(source) do |mod|
      monitor = CrystalVerifier::Analysis::MonitorAnalyzer.new(
        mod,
        invariants: {"GuardedRescue" => ["@count >= 0"]},
      )
      vcs = monitor.emit_monitor_invariant_vcs
      vcs.scan("try_ensure_unwind").size.should be >= 2
      vcs.should contain("-1")
    end
  end
end
