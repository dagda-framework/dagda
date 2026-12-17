#+test
package sdlhost

import "core:testing"
import "dagda:dagda"

@(test)
test_atspi_table_children :: proc(t: ^testing.T) {
	nodes := [?]Accessibility_Node{
		{id = 0, role = .Table}, {id = 5, role = .Table_Header, parent = 0},
		{id = 7, role = .Column_Header, parent = 5}, {id = 4, role = .Row, parent = 0},
		{id = 3, role = .Cell, parent = 4}, {id = 2, parent = 3},
	}
	elements: [len(nodes)]dagda.Resolved_Element
	for node, i in nodes { elements[i] = {info = {id = node.id}, kind = .Label} }
	links := [?]dagda.Resolved_Text_Link{{id = 3, action_id = 9}}
	tree: Atspi_Tree
	defer atspi_tree_destroy(&tree)
	testing.expect(t, atspi_tree_build(&tree, {elements = elements[:], text_links = links[:]}, nodes[:]))
	testing.expect_value(t, len(tree.children[nil]), 1)
	testing.expect_value(t, len(tree.children[0]), 2)
	for node in nodes {
		ref := Atspi_Ref{node.id, false}
		pos := tree.positions[ref]
		testing.expect(t, pos.parent == node.parent)
		testing.expect_value(t, tree.children[node.parent][pos.sibling], ref)
	}
	testing.expect_value(t, tree.children[0][0].id, dagda.Object_Id(5))
	testing.expect_value(t, tree.children[0][1].id, dagda.Object_Id(4))
	testing.expect_value(t, tree.children[3][0], Atspi_Ref{9, true})
	testing.expect_value(t, tree.children[3][1], Atspi_Ref{2, false})
}

@(test)
test_atspi_walk_10000_nodes :: proc(t: ^testing.T) {
	count :: 10_000
	nodes := make([]Accessibility_Node, count)
	defer delete(nodes)
	elements := make([]dagda.Resolved_Element, count)
	defer delete(elements)
	for &node, i in nodes {
		node.id = dagda.Object_Id(i)
		if i > 0 { node.parent = dagda.Object_Id((i-1)/3) }
		elements[i] = {info = {id = node.id}, kind = .Label}
	}
	tree: Atspi_Tree
	defer atspi_tree_destroy(&tree)
	testing.expect(t, atspi_tree_build(&tree, {elements = elements}, nodes))
	// Walk only published child lists, without access to the frame or declarations.
	// Count actual edges visited, independent of clock speed and CI load.
	pending: [dynamic]Atspi_Ref
	defer delete(pending)
	append(&pending, ..tree.children[nil][:])
	visits, edges := 0, 0
	for len(pending) != 0 {
		ref := pop(&pending)
		visits += 1
		for child, i in tree.children[ref.id] {
			pos := tree.positions[child]
			testing.expect(t, pos.parent == ref.id && pos.sibling == i)
			append(&pending, child)
			edges += 1
		}
	}
	testing.expect_value(t, visits, count)
	testing.expect_value(t, edges, count - 1)
}
