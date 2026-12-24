require "./spec_helper"
require "../src/analysis/escape_analyzer"
require "../src/analysis/mt_auditor"

private def ret_sp(file : String, line : Int32, col : Int32 = 1) : CIR::Span
  CIR::Span.new(file, line, col)
end

private def ret_mod(
  types : Array(CIR::TypeDef) = [] of CIR::TypeDef,
  functions : Array(CIR::Function) = [] of CIR::Function,
) : CIR::Module
  CIR::Module.new(
    entrypoint: "ret.cr",
    drift_hash: "0" * 64,
    types: types,
    functions: functions,
  )
end

private def var_expr(name : String, type_name : String, file : String, line : Int32, col : Int32 = 1) : CIR::Expr
  CIR::Expr.new(kind: "var", type_name: type_name, name: name, span: ret_sp(file, line, col))
end

private def spawn_stmt(body : Array(CIR::Stmt), file : String, line : Int32) : CIR::Stmt
  CIR::Stmt.new(kind: "spawn", body: body, span: ret_sp(file, line, 5))
end

private def use_stmt(name : String, type_name : String, file : String, line : Int32, method : String = "size") : CIR::Stmt
  CIR::Stmt.new(
    kind: "expr",
    expr: CIR::Expr.new(
      kind: "call",
      type_name: "Nil",
      name: method,
      target: var_expr(name, type_name, file, line, 5),
      span: ret_sp(file, line, 5),
    ),
    span: ret_sp(file, line, 5),
  )
end

private def mt000_findings(fn : CIR::Function, types : Array(CIR::TypeDef) = [] of CIR::TypeDef) : Array(CIR::Diagnostic)
  diags = CrystalVerifier::Analysis::MTAuditor.new(ret_mod(types, [fn])).audit
  diags.select { |d| d.code == CrystalVerifier::Analysis::MTAuditor::CODE_ALIAS_AFTER_SEND }
end

describe "EscapeAnalyzer terminating return/raise in loop move tracking" do
  it "reports 0 MT000 for loop with if cond; spawn { use(x) }; return; end" do
    fn = CIR::Function.new(
      id: "Worker#run_once",
      owner: "Worker",
      name: "run_once",
      params: [CIR::Param.new("client", "Socket")],
      return_type: "Nil",
      effects: [CIR::Effect::CanYield],
      body: [
        CIR::Stmt.new(
          kind: "while",
          cond: CIR::Expr.new(kind: "lit_bool", type_name: "Bool", value: JSON::Any.new(true), span: ret_sp("w.cr", 1)),
          body: [
            CIR::Stmt.new(
              kind: "if",
              cond: var_expr("ready", "Bool", "w.cr", 2),
              body: [
                spawn_stmt([use_stmt("client", "Socket", "w.cr", 3, "forward")], "w.cr", 3),
                CIR::Stmt.new(kind: "return", span: ret_sp("w.cr", 4)),
              ],
              span: ret_sp("w.cr", 2),
            ),
            use_stmt("client", "Socket", "w.cr", 6, "accept"),
          ],
          span: ret_sp("w.cr", 1),
        ),
      ],
      span: ret_sp("w.cr", 1),
    )

    mt000_findings(fn).should be_empty
  end

  it "reports 0 MT000 for client_listeners.cr dispatch pattern (assign from @lock.synchronize with returning branch)" do
    listener_td = CIR::TypeDef.new(
      name: "Listener",
      kind: CIR::TypeKind::Class,
      span: ret_sp("cl.cr", 1),
      fields: [CIR::Field.new("@kind", "Symbol", span: ret_sp("cl.cr", 2))],
    )
    server_td = CIR::TypeDef.new(
      name: "ClientListeners",
      kind: CIR::TypeKind::Class,
      span: ret_sp("cl.cr", 5),
      fields: [CIR::Field.new("@lock", "Mutex", span: ret_sp("cl.cr", 6))],
    )

    sync_stmt = CIR::Stmt.new(
      kind: "sync",
      lock_name: "@lock",
      body: [
        CIR::Stmt.new(
          kind: "if",
          cond: CIR::Expr.new(kind: "ivar", type_name: "Bool", name: "@closed", span: ret_sp("cl.cr", 215)),
          body: [
            CIR::Stmt.new(
              kind: "return",
              expr: CIR::Expr.new(
                kind: "call",
                type_name: "Nil",
                name: "close",
                target: var_expr("client", "Socket", "cl.cr", 215, 18),
                span: ret_sp("cl.cr", 215, 18),
              ),
              span: ret_sp("cl.cr", 215, 11),
            ),
          ],
          span: ret_sp("cl.cr", 215),
        ),
        CIR::Stmt.new(
          kind: "if",
          cond: var_expr("is_servers", "Bool", "cl.cr", 217),
          body: [
            CIR::Stmt.new(kind: "expr", expr: var_expr("route", "ProtocolServers", "cl.cr", 217), span: ret_sp("cl.cr", 217)),
          ],
          else_body: [
            CIR::Stmt.new(
              kind: "if",
              cond: var_expr("is_leader", "Bool", "cl.cr", 218),
              body: [
                spawn_stmt([
                  CIR::Stmt.new(
                    kind: "expr",
                    expr: CIR::Expr.new(
                      kind: "call",
                      type_name: "Nil",
                      name: "forward_to",
                      args: [
                        var_expr("l", "Listener", "cl.cr", 222, 65),
                        var_expr("client", "Socket", "cl.cr", 222, 68),
                        var_expr("route", "Leader", "cl.cr", 222, 76),
                      ],
                      span: ret_sp("cl.cr", 222, 54),
                    ),
                    span: ret_sp("cl.cr", 222, 54),
                  ),
                ], "cl.cr", 222),
                CIR::Stmt.new(kind: "return", span: ret_sp("cl.cr", 223)),
              ],
              else_body: [
                CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "lit_nil", type_name: "Nil", span: ret_sp("cl.cr", 224)), span: ret_sp("cl.cr", 224)),
              ],
              span: ret_sp("cl.cr", 218),
            ),
          ],
          span: ret_sp("cl.cr", 217),
        ),
      ],
      span: ret_sp("cl.cr", 214),
    )

    fn = CIR::Function.new(
      id: "ClientListeners#dispatch",
      owner: "ClientListeners",
      name: "dispatch",
      params: [
        CIR::Param.new("l", "Listener"),
        CIR::Param.new("client", "Socket"),
      ],
      return_type: "Nil",
      effects: [CIR::Effect::CanYield, CIR::Effect::SharedMut],
      body: [
        CIR::Stmt.new(
          kind: "while",
          cond: CIR::Expr.new(kind: "lit_bool", type_name: "Bool", value: JSON::Any.new(true), span: ret_sp("cl.cr", 213)),
          body: [
            CIR::Stmt.new(
              kind: "assign",
              target: "servers",
              expr: CIR::Expr.new(
                kind: "call",
                type_name: "ProtocolServers?",
                name: "synchronize",
                target: CIR::Expr.new(kind: "ivar", type_name: "Mutex", name: "@lock", span: ret_sp("cl.cr", 214, 19)),
                inlined_block: [sync_stmt],
                span: ret_sp("cl.cr", 214, 19),
              ),
              span: ret_sp("cl.cr", 214),
            ),
            CIR::Stmt.new(
              kind: "if",
              cond: var_expr("servers", "ProtocolServers?", "cl.cr", 227),
              body: [
                CIR::Stmt.new(
                  kind: "expr",
                  expr: CIR::Expr.new(
                    kind: "call",
                    type_name: "Nil",
                    name: "accept",
                    args: [
                      var_expr("client", "Socket", "cl.cr", 234, 30),
                      var_expr("l", "Listener", "cl.cr", 234, 38),
                    ],
                    span: ret_sp("cl.cr", 234),
                  ),
                  span: ret_sp("cl.cr", 234),
                ),
                CIR::Stmt.new(kind: "return", span: ret_sp("cl.cr", 238)),
              ],
              span: ret_sp("cl.cr", 227),
            ),
          ],
          span: ret_sp("cl.cr", 213),
        ),
      ],
      span: ret_sp("cl.cr", 212),
    )

    mt000_findings(fn, [listener_td, server_td]).should be_empty
  end

  it "still flags MT000 for loop with if cond; spawn { use(x) }; end (no return)" do
    fn = CIR::Function.new(
      id: "Worker#run_loop",
      owner: "Worker",
      name: "run_loop",
      params: [CIR::Param.new("buf", "Bytes")],
      return_type: "Nil",
      effects: [CIR::Effect::CanYield],
      body: [
        CIR::Stmt.new(
          kind: "while",
          cond: CIR::Expr.new(kind: "lit_bool", type_name: "Bool", value: JSON::Any.new(true), span: ret_sp("loop.cr", 1)),
          body: [
            CIR::Stmt.new(
              kind: "if",
              cond: var_expr("flag", "Bool", "loop.cr", 2),
              body: [
                spawn_stmt([use_stmt("buf", "Bytes", "loop.cr", 3)], "loop.cr", 3),
              ],
              span: ret_sp("loop.cr", 2),
            ),
          ],
          span: ret_sp("loop.cr", 1),
        ),
      ],
      span: ret_sp("loop.cr", 1),
    )

    mt000 = mt000_findings(fn)
    mt000.size.should eq(1)
    mt000.first.message.should contain("buf")
  end

  it "still flags MT000 for sequential spawn { use(x) }; use(x); return" do
    fn = CIR::Function.new(
      id: "Worker#seq_reuse",
      owner: "Worker",
      name: "seq_reuse",
      params: [CIR::Param.new("buf", "Bytes")],
      return_type: "Nil",
      effects: [CIR::Effect::CanYield],
      body: [
        spawn_stmt([use_stmt("buf", "Bytes", "seq.cr", 2)], "seq.cr", 2),
        use_stmt("buf", "Bytes", "seq.cr", 3),
        CIR::Stmt.new(kind: "return", span: ret_sp("seq.cr", 4)),
      ],
      span: ret_sp("seq.cr", 1),
    )

    mt000 = mt000_findings(fn)
    mt000.size.should eq(1)
    mt000.first.span.to_s.should eq("seq.cr:3:5")
  end

  it "still flags MT000 in ensure when body does spawn { use(x) }; return" do
    fn = CIR::Function.new(
      id: "Worker#ensure_reuse",
      owner: "Worker",
      name: "ensure_reuse",
      params: [CIR::Param.new("buf", "Bytes")],
      return_type: "Nil",
      effects: [CIR::Effect::CanYield],
      body: [
        CIR::Stmt.new(
          kind: "try_ensure",
          body: [
            spawn_stmt([use_stmt("buf", "Bytes", "ens.cr", 2)], "ens.cr", 2),
            CIR::Stmt.new(kind: "return", span: ret_sp("ens.cr", 3)),
          ],
          ensure_body: [
            use_stmt("buf", "Bytes", "ens.cr", 5),
          ],
          span: ret_sp("ens.cr", 1),
        ),
      ],
      span: ret_sp("ens.cr", 1),
    )

    mt000 = mt000_findings(fn)
    mt000.size.should eq(1)
    mt000.first.span.to_s.should eq("ens.cr:5:5")
  end

  it "does not resurrect move from exiting try body past try_ensure when rescue falls through" do
    fn = CIR::Function.new(
      id: "Worker#rescue_fallthrough",
      owner: "Worker",
      name: "rescue_fallthrough",
      params: [CIR::Param.new("buf", "Bytes")],
      return_type: "Nil",
      effects: [CIR::Effect::CanYield],
      body: [
        CIR::Stmt.new(
          kind: "try_ensure",
          body: [
            spawn_stmt([use_stmt("buf", "Bytes", "res.cr", 2)], "res.cr", 2),
            CIR::Stmt.new(kind: "return", span: ret_sp("res.cr", 3)),
          ],
          else_body: [
            CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "lit_nil", type_name: "Nil", span: ret_sp("res.cr", 5)), span: ret_sp("res.cr", 5)),
          ],
          ensure_body: [
            CIR::Stmt.new(kind: "expr", expr: CIR::Expr.new(kind: "lit_nil", type_name: "Nil", span: ret_sp("res.cr", 7)), span: ret_sp("res.cr", 7)),
          ],
          span: ret_sp("res.cr", 1),
        ),
        use_stmt("buf", "Bytes", "res.cr", 9),
      ],
      span: ret_sp("res.cr", 1),
    )

    mt000_findings(fn).should be_empty
  end

  it "reports 0 MT000 for loop with if cond; spawn { use(x) }; raise; end" do
    fn = CIR::Function.new(
      id: "Worker#raise_exit",
      owner: "Worker",
      name: "raise_exit",
      params: [CIR::Param.new("buf", "Bytes")],
      return_type: "Nil",
      effects: [CIR::Effect::CanYield, CIR::Effect::MayRaise],
      body: [
        CIR::Stmt.new(
          kind: "while",
          cond: CIR::Expr.new(kind: "lit_bool", type_name: "Bool", value: JSON::Any.new(true), span: ret_sp("raise.cr", 1)),
          body: [
            CIR::Stmt.new(
              kind: "if",
              cond: var_expr("failed", "Bool", "raise.cr", 2),
              body: [
                spawn_stmt([use_stmt("buf", "Bytes", "raise.cr", 3)], "raise.cr", 3),
                CIR::Stmt.new(kind: "raise", message: "boom", span: ret_sp("raise.cr", 4)),
              ],
              span: ret_sp("raise.cr", 2),
            ),
            use_stmt("buf", "Bytes", "raise.cr", 6),
          ],
          span: ret_sp("raise.cr", 1),
        ),
      ],
      span: ret_sp("raise.cr", 1),
    )

    mt000_findings(fn).should be_empty
  end

  it "still flags MT000 in ensure when try body exits via if branch with return" do
    fn = CIR::Function.new(
      id: "Worker#ensure_if_return",
      owner: "Worker",
      name: "ensure_if_return",
      params: [CIR::Param.new("buf", "Bytes")],
      return_type: "Nil",
      effects: [CIR::Effect::CanYield],
      body: [
        CIR::Stmt.new(
          kind: "try_ensure",
          body: [
            CIR::Stmt.new(
              kind: "if",
              cond: var_expr("early", "Bool", "ens_if.cr", 2),
              body: [
                spawn_stmt([use_stmt("buf", "Bytes", "ens_if.cr", 3)], "ens_if.cr", 3),
                CIR::Stmt.new(kind: "return", span: ret_sp("ens_if.cr", 4)),
              ],
              span: ret_sp("ens_if.cr", 2),
            ),
          ],
          ensure_body: [
            use_stmt("buf", "Bytes", "ens_if.cr", 7),
          ],
          span: ret_sp("ens_if.cr", 1),
        ),
      ],
      span: ret_sp("ens_if.cr", 1),
    )

    mt000 = mt000_findings(fn)
    mt000.size.should eq(1)
    mt000.first.span.to_s.should eq("ens_if.cr:7:5")
  end

  it "still flags MT000 in ensure when both if and else branches return after move" do
    fn = CIR::Function.new(
      id: "Worker#ensure_both_return",
      owner: "Worker",
      name: "ensure_both_return",
      params: [CIR::Param.new("buf", "Bytes")],
      return_type: "Nil",
      effects: [CIR::Effect::CanYield],
      body: [
        CIR::Stmt.new(
          kind: "try_ensure",
          body: [
            CIR::Stmt.new(
              kind: "if",
              cond: var_expr("flag", "Bool", "ens_both.cr", 2),
              body: [
                spawn_stmt([use_stmt("buf", "Bytes", "ens_both.cr", 3)], "ens_both.cr", 3),
                CIR::Stmt.new(kind: "return", span: ret_sp("ens_both.cr", 4)),
              ],
              else_body: [
                CIR::Stmt.new(kind: "return", span: ret_sp("ens_both.cr", 6)),
              ],
              span: ret_sp("ens_both.cr", 2),
            ),
          ],
          ensure_body: [
            use_stmt("buf", "Bytes", "ens_both.cr", 9),
          ],
          span: ret_sp("ens_both.cr", 1),
        ),
      ],
      span: ret_sp("ens_both.cr", 1),
    )

    mt000 = mt000_findings(fn)
    mt000.size.should eq(1)
    mt000.first.span.to_s.should eq("ens_both.cr:9:5")
  end

  it "still flags MT000 after while loop when branch moves and breaks before return" do
    fn = CIR::Function.new(
      id: "Worker#while_break_reuse",
      owner: "Worker",
      name: "while_break_reuse",
      params: [CIR::Param.new("buf", "Bytes")],
      return_type: "Nil",
      effects: [CIR::Effect::CanYield],
      body: [
        CIR::Stmt.new(
          kind: "while",
          cond: var_expr("running", "Bool", "brk.cr", 1),
          body: [
            CIR::Stmt.new(
              kind: "if",
              cond: var_expr("done", "Bool", "brk.cr", 2),
              body: [
                spawn_stmt([use_stmt("buf", "Bytes", "brk.cr", 3)], "brk.cr", 3),
                CIR::Stmt.new(kind: "break", span: ret_sp("brk.cr", 4)),
              ],
              span: ret_sp("brk.cr", 2),
            ),
            CIR::Stmt.new(kind: "return", span: ret_sp("brk.cr", 6)),
          ],
          span: ret_sp("brk.cr", 1),
        ),
        use_stmt("buf", "Bytes", "brk.cr", 8),
      ],
      span: ret_sp("brk.cr", 1),
    )

    mt000 = mt000_findings(fn)
    mt000.size.should eq(1)
    mt000.first.span.to_s.should eq("brk.cr:8:5")
  end
end
