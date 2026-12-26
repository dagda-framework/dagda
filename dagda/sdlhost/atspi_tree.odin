package sdlhost

import "dagda:dagda"

// Element, text-link and inline-image paths are separate AT-SPI namespaces.
Atspi_Ref_Kind :: enum u8 {
	Element,
	Link,
	Image, // an inline image with alt text; id is a11y_inline_image_id
}

Atspi_Ref :: struct {
	id:   dagda.Object_Id,
	kind: Atspi_Ref_Kind,
}

Atspi_Position :: struct {
	parent: Maybe(dagda.Object_Id),
	frame_index, sibling: int,
}

Atspi_Tree :: struct {
	children: map[Maybe(dagda.Object_Id)][dynamic]Atspi_Ref,
	positions: map[Atspi_Ref]Atspi_Position,
	declarations: map[dagda.Object_Id]int,
}

atspi_tree_destroy :: proc(tree: ^Atspi_Tree) {
	for _, children in tree.children { delete(children) }
	delete(tree.children)
	delete(tree.positions)
	delete(tree.declarations)
	tree^ = {}
}

@(private = "file")
atspi_add_child :: proc(tree: ^Atspi_Tree, parent: Maybe(dagda.Object_Id), child: Atspi_Ref, index: int) -> bool {
	children := &tree.children[parent]
	if children == nil {
		list, err := map_insert(&tree.children, parent, {})
		if err != nil { return false }
		children = list
	}
	position := Atspi_Position{parent, index, len(children^)}
	if _, err := append(children, child); err != nil { return false }
	_, err := map_insert(&tree.positions, child, position)
	return err == nil
}

// Build once per published frame. Links, then inline images with alt text,
// precede element children in the Accessible interface. A link's
// frame_index is into frame.text_links, an image's into frame.inline_images.
atspi_tree_build :: proc(tree: ^Atspi_Tree, frame: dagda.Frame, nodes: []Accessibility_Node) -> bool {
	for node, i in nodes {
		if node.id in tree.declarations { continue } // first declaration wins, as in a11y_find_node
		if _, err := map_insert(&tree.declarations, node.id, i); err != nil { return false }
	}
	for link, i in frame.text_links {
		if !atspi_add_child(tree, link.id, {link.action_id, .Link}, i) { return false }
	}
	for img, i in frame.inline_images {
		if !a11y_inline_image_exposed(img) || dagda.is_masked_field(frame, img.id) { continue }
		if !atspi_add_child(tree, img.id, {a11y_inline_image_id(img.id, img.start), .Image}, i) { return false }
	}
	for el, i in frame.elements {
		if dagda.is_decoration(el.kind) || el.window_overlay { continue }
		parent: Maybe(dagda.Object_Id)
		if n, ok := tree.declarations[el.info.id]; ok { parent = nodes[n].parent }
		if !atspi_add_child(tree, parent, {el.info.id, .Element}, i) { return false }
	}
	return true
}
