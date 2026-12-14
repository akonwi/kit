// Package markdownast reads the fields of Goldmark's AST that Ard interop
// doesn't reach: those promoted from unexported embedded structs (ADR 0088).
package markdownast

import "github.com/yuin/goldmark/ast"

// LinkDestination is link's destination.
func LinkDestination(link *ast.Link) []byte {
	return link.Destination
}

// ImageDestination is image's destination.
func ImageDestination(image *ast.Image) []byte {
	return image.Destination
}
