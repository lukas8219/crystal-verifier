require "file_utils"
require "./spec_helper"
require "../src/analysis/confinement_analyzer"
require "../src/runtime/fiber_confined"

private def p3_span(file = "test.cr", line = 1, col = 1) : CIR::Span
  CIR::Span.new(file, line, col)
end

private def p3_call(target : CIR::Expr, method : String, line = 10, col = 5) : CIR::Expr
  CIR::Expr.new(
    kind: "call",
    type_name: "Nil",
    name: method,
    target: target,
    span: p3_span("test.cr", line, col),
  )
end

private def p3_module(
  types : Array(CIR::TypeDef) = [] of CIR::TypeDef,
  functions : Array(CIR::Function) = [] of CIR::Function,
) : CIR::Module
  CIR::Module.new(
    entrypoint: "test.cr",
    drift_hash: "p3-test",
    types: types,
    functions: functions,
  )
end

private class P3SampleConfined
  include CrystalVerifier::FiberConfined

  def touch : Nil
    assert_confined!("touch")
  end
end

describe CrystalVerifier::FiberConfined do
  it "allows repeated calls from the same fiber" do
    obj = P3SampleConfined.new
    obj.touch
    obj.assert_confined!("direct")
  end

  it "raises ConfinementError on cross-fiber access with -Dverify_confinement and is a no-op without it" do
    dir = File.tempname("cv_p3_runtime")
    Dir.mkdir_p(dir)
    begin
      runtime_path = File.expand_path("../src/runtime/fiber_confined.cr", __DIR__)
      File.copy(runtime_path, File.join(dir, "fiber_confined.cr"))
      snippet_path = File.join(dir, "check.cr")
      File.write(snippet_path, <<-CRYSTAL)
        require "./fiber_confined"

        class SampleBox
          include CrystalVerifier::FiberConfined

          def ping : Nil
            assert_confined!("ping")
          end
        end

        box = SampleBox.new
        box.ping

        ch = Channel(String).new
        spawn do
          begin
            box.ping
            ch.send("ok")
          rescue ex : CrystalVerifier::ConfinementError
            ch.send("breach:\#{ex.message}")
          end
        end
        puts ch.receive
        CRYSTAL

      # With -Dverify_confinement: second fiber raises ConfinementError.
      checked_out = IO::Memory.new
      checked_err = IO::Memory.new
      checked_status = Process.run(
        "crystal",
        ["run", "-Dverify_confinement", snippet_path],
        output: checked_out,
        error: checked_err,
      )
      checked_status.success?.should be_true, checked_err.to_s
      output = checked_out.to_s.strip
      output.should start_with("breach:")
      output.should contain("SampleBox (ping)")
      output.should contain("owned by fiber")
      output.should contain("accessed from fiber")

      # Without -Dverify_confinement: assert_confined! is a no-op.
      unchecked_out = IO::Memory.new
      unchecked_err = IO::Memory.new
      unchecked_status = Process.run(
        "crystal",
        ["run", snippet_path],
        output: unchecked_out,
        error: unchecked_err,
      )
      unchecked_status.success?.should be_true, unchecked_err.to_s
      unchecked_out.to_s.strip.should eq("ok")
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

describe CrystalVerifier::Analysis::ConfinementAnalyzer do
  it "allows explicitly listed safe methods and implicit new/initialize from external types" do
    mod = p3_module(
      types: [
        CIR::TypeDef.new("QueueBuffer", CIR::TypeKind::Class, p3_span),
        CIR::TypeDef.new("ExternalWorker", CIR::TypeKind::Class, p3_span),
      ],
      functions: [
        CIR::Function.new(
          id: "ExternalWorker#run",
          owner: "ExternalWorker",
          name: "run",
          params: [CIR::Param.new("buf", "QueueBuffer")],
          return_type: "Nil",
          effects: [] of CIR::Effect,
          body: [
            CIR::Stmt.new(
              kind: "expr",
              expr: p3_call(CIR::Expr.new("var", "QueueBuffer", p3_span, name: "buf"), "close", 12, 5),
              span: p3_span("test.cr", 12, 5),
            ),
            CIR::Stmt.new(
              kind: "expr",
              expr: p3_call(CIR::Expr.new("const", "QueueBuffer", p3_span, name: "QueueBuffer"), "new", 13, 5),
              span: p3_span("test.cr", 13, 5),
            ),
          ],
          calls: ["QueueBuffer#close", "QueueBuffer#new", "QueueBuffer#initialize"],
          span: p3_span("test.cr", 10, 3),
        ),
      ],
    )

    analyzer = CrystalVerifier::Analysis::ConfinementAnalyzer.new(
      mod,
      {"QueueBuffer" => ["close"]},
    )
    analyzer.confined_types.should eq(Set{"QueueBuffer"})
    analyzer.confined_type?("QueueBuffer").should be_true
    analyzer.confined_type?("QueueBuffer?").should be_true
    analyzer.confined_type?("ExternalWorker").should be_false
    analyzer.audit.should be_empty
  end

  it "allows any method called by a declared caller:<OwnerType>" do
    mod = p3_module(
      types: [
        CIR::TypeDef.new("QueueBuffer", CIR::TypeKind::Class, p3_span),
        CIR::TypeDef.new("OwnerLoop", CIR::TypeKind::Class, p3_span),
      ],
      functions: [
        CIR::Function.new(
          id: "OwnerLoop#step",
          owner: "OwnerLoop",
          name: "step",
          params: [CIR::Param.new("buf", "QueueBuffer")],
          return_type: "Nil",
          effects: [] of CIR::Effect,
          body: [
            CIR::Stmt.new(
              kind: "expr",
              expr: p3_call(CIR::Expr.new("var", "QueueBuffer", p3_span, name: "buf"), "mutate_unsafe", 20, 7),
              span: p3_span("test.cr", 20, 7),
            ),
          ],
          calls: ["QueueBuffer#drain"],
          span: p3_span("test.cr", 18, 3),
        ),
      ],
    )

    analyzer = CrystalVerifier::Analysis::ConfinementAnalyzer.new(
      mod,
      {"QueueBuffer" => ["caller:OwnerLoop"]},
    )
    analyzer.audit.should be_empty
  end

  it "flags MT008_CONFINEMENT_BREACH for unauthorized AST calls and fn.calls fallbacks" do
    mod = p3_module(
      types: [
        CIR::TypeDef.new("QueueBuffer", CIR::TypeKind::Class, p3_span),
        CIR::TypeDef.new("RogueFiber", CIR::TypeKind::Class, p3_span),
      ],
      functions: [
        CIR::Function.new(
          id: "RogueFiber#steal",
          owner: "RogueFiber",
          name: "steal",
          params: [CIR::Param.new("buf", "QueueBuffer")],
          return_type: "Nil",
          effects: [] of CIR::Effect,
          body: [
            CIR::Stmt.new(
              kind: "if",
              cond: CIR::Expr.new("literal", "Bool", p3_span("test.cr", 30, 5)),
              body: [
                # Receiver type is Unknown so analyzer resolves from fn.params.
                CIR::Stmt.new(
                  kind: "expr",
                  expr: p3_call(CIR::Expr.new("var", "Unknown", p3_span("test.cr", 31, 7), name: "buf"), "push", 31, 7),
                  span: p3_span("test.cr", 31, 7),
                ),
              ],
              span: p3_span("test.cr", 30, 5),
            ),
          ],
          # QueueBuffer#push is already covered via AST; QueueBuffer#pop is fallback-only.
          calls: ["QueueBuffer#push", "QueueBuffer#pop", "QueueBuffer#close"],
          span: p3_span("test.cr", 29, 3),
        ),
      ],
    )

    analyzer = CrystalVerifier::Analysis::ConfinementAnalyzer.new(
      mod,
      {"QueueBuffer" => ["close", "caller:OwnerLoop"]},
    )
    diags = analyzer.audit
    diags.size.should eq(2)
    diags.all? { |d| d.code == "MT008_CONFINEMENT_BREACH" && d.severity == "error" }.should be_true

    push_diag = diags.find { |d| d.message.includes?("QueueBuffer#push") }
    push_diag.should_not be_nil
    push_diag.not_nil!.span.line.should eq(31)
    push_diag.not_nil!.message.should contain("RogueFiber#steal")

    pop_diag = diags.find { |d| d.message.includes?("QueueBuffer#pop") }
    pop_diag.should_not be_nil
    pop_diag.not_nil!.span.line.should eq(29)
    pop_diag.not_nil!.message.should contain("RogueFiber#steal")
  end

  it "generates a self-contained overlay that skips structs and compiles with -Dverify_confinement" do
    mod = p3_module(
      types: [
        CIR::TypeDef.new("Demo::Worker", CIR::TypeKind::Class, p3_span),
        CIR::TypeDef.new("Demo::Point", CIR::TypeKind::Struct, p3_span),
      ],
      functions: [
        CIR::Function.new(
          id: "Demo::Worker#flush",
          owner: "Demo::Worker",
          name: "flush",
          params: [] of CIR::Param,
          return_type: "Nil",
          effects: [] of CIR::Effect,
          body: [] of CIR::Stmt,
          span: p3_span,
        ),
        CIR::Function.new(
          id: "Demo::Worker#write",
          owner: "Demo::Worker",
          name: "write",
          params: [CIR::Param.new("data", "Bytes")],
          return_type: "Nil",
          effects: [] of CIR::Effect,
          body: [] of CIR::Stmt,
          span: p3_span,
        ),
      ],
    )

    overlay = CrystalVerifier::Analysis::ConfinementAnalyzer.generate_overlay(
      {
        "Demo::Worker" => ["flush", "write", "caller:Demo::Loop"],
        "Demo::Point"  => ["reset"],
      },
      mod,
    )

    overlay.should contain("{% if flag?(:verify_confinement) %}")
    overlay.should contain("class ConfinementError < Exception")
    overlay.should contain("module FiberConfined")
    overlay.should contain("class ::Demo::Worker")
    overlay.should contain("def flush")
    overlay.should contain("assert_confined!(\"Demo::Worker#flush\")")
    overlay.should contain("previous_def")
    overlay.should_not contain("class ::Demo::Point")
    overlay.should_not contain("def write\n")

    dir = File.tempname("cv_p3_overlay")
    Dir.mkdir_p(dir)
    begin
      target_path = File.join(dir, "app.cr")
      overlay_path = File.join(dir, "overlay.cr")
      File.write(overlay_path, overlay)
      File.write(target_path, <<-CRYSTAL)
        module Demo
          struct Point
            property x : Int32 = 0
          end

          class Worker
            @count = 0

            def flush : Nil
              @count = 0
            end

            def write(data : Bytes) : Nil
              @count += data.size
            end
          end
        end

        require "./overlay"

        w = Demo::Worker.new
        w.flush
        w.write(Bytes[1, 2])
        CRYSTAL

      err = IO::Memory.new
      status = Process.run(
        "crystal",
        ["build", "--no-codegen", "-Dverify_confinement", target_path],
        error: err,
      )
      status.success?.should be_true, err.to_s
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
