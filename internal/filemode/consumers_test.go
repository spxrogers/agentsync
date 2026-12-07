package filemode

import (
	"go/ast"
	"go/parser"
	"go/token"
	"path/filepath"
	"testing"
)

// Linux cannot distinguish the old permission comparison from Equal at
// runtime. Keep both decisions on the host-aware helper without banning
// legitimate uses of Perm, such as preparing the argument to os.Chmod.
func TestPermissionDecisionsUseHostComparison(t *testing.T) {
	tests := []struct {
		name, file, method string
	}{
		{"CLI drift", "cli/planwalk.go", "opModeDrifted"},
		{"writer convergence", "render/writer.go", "Write"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			path := filepath.Join("..", filepath.FromSlash(tt.file))
			src, err := parser.ParseFile(token.NewFileSet(), path, nil, 0)
			if err != nil {
				t.Fatal(err)
			}
			for _, decl := range src.Decls {
				fn, ok := decl.(*ast.FuncDecl)
				if !ok || fn.Recv == nil || fn.Name.Name != tt.method {
					continue
				}
				if usesHostComparison(fn.Body) {
					return
				}
			}
			t.Fatalf("%s: %s must use filemode.Equal to decide permission drift", path, tt.method)
		})
	}
}

func usesHostComparison(body *ast.BlockStmt) bool {
	found := false
	ast.Inspect(body, func(n ast.Node) bool {
		switch stmt := n.(type) {
		case *ast.IfStmt:
			found = found || isHostMismatch(stmt.Cond)
		case *ast.ReturnStmt:
			found = found || len(stmt.Results) == 1 && isHostMismatch(stmt.Results[0])
		}
		return !found
	})
	return found
}

func isHostMismatch(expr ast.Expr) bool {
	switch x := ast.Unparen(expr).(type) {
	case *ast.BinaryExpr:
		return x.Op == token.LAND && (isHostMismatch(x.X) || isHostMismatch(x.Y))
	case *ast.UnaryExpr:
		if x.Op != token.NOT {
			return false
		}
		call, ok := ast.Unparen(x.X).(*ast.CallExpr)
		if !ok {
			return false
		}
		sel, ok := call.Fun.(*ast.SelectorExpr)
		if !ok || sel.Sel.Name != "Equal" {
			return false
		}
		pkg, ok := sel.X.(*ast.Ident)
		return ok && pkg.Name == "filemode"
	default:
		return false
	}
}
