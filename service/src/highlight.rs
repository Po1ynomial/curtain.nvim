//! Optional, paint-only previews. Only syntax spans that survived Typst
//! evaluation can match. Never guess where a detached glyph came from.
use std::collections::HashSet;

use typst::layout::{Frame, FrameItem, Point};
use typst::syntax::{LinkedNode, Side, Span, SyntaxKind as K, SyntaxNode};
use typst::visualize::{Color, Geometry, Paint};

use crate::{Equation, Snapshot, asset::Image};

/// Keep the exact layout and syntax that produced an ordinary image. Even if
/// an unrelated overlay retires the world, cursor moves need no compilation.
pub struct Layout {
    equation: Equation,
    syntax: SyntaxNode,
    height: u32,
}

impl Snapshot {
    pub fn highlight_layout(&self, index: usize, equation: Equation, base: &Image) -> Layout {
        Layout {
            equation,
            syntax: self.candidates[index].syntax.clone(),
            height: base.height,
        }
    }
}

impl Layout {
    /// Return the reusable byte columns on this line and, only when visible
    /// ink changed, the replacement image. `byte` is equation-relative.
    pub fn highlight(
        &self,
        byte: usize,
        col: usize,
        insert: bool,
        color: [u8; 3],
    ) -> ([usize; 2], Option<tiny_skia::Pixmap>) {
        let (columns, target) = select(&self.syntax, byte, col, insert);
        let image = target.and_then(|node| {
            let mut spans = HashSet::new();
            collect(node.get(), &mut spans);
            let [r, g, b] = color;
            let frame = recolor(&self.equation.frame, &Color::from_u8(r, g, b, 255), &spans)?;
            // The ordinary image alone decides whether inline margins are
            // cropped. A tint must never change the terminal grid.
            let full = Equation {
                frame,
                ..self.equation
            }
            .rasterize();
            if full.height() == self.height {
                return Some(full);
            }
            let top = full.height().checked_sub(self.height)? / 2;
            full.clone_rect(tiny_skia::IntRect::from_xywh(
                0,
                top as i32,
                full.width(),
                self.height,
            )?)
        });
        (columns, image)
    }
}

fn select(
    syntax: &SyntaxNode,
    byte: usize,
    col: usize,
    insert: bool,
) -> ([usize; 2], Option<LinkedNode<'_>>) {
    let root = LinkedNode::new(syntax);
    let Some(leaf) = root.leaf_at(byte, Side::After) else {
        return ([col, col + 1], None);
    };
    let offset = byte - leaf.offset();
    let mut columns = [col.saturating_sub(offset), col + (leaf.range().end - byte)];
    let mut selected = target(leaf);
    if insert && selected.is_none() {
        // Only the first byte of trivia can select its left neighbor.
        if offset == 0 && col > 0 {
            selected = root.leaf_at(byte, Side::Before).and_then(target);
            columns[1] = col + 1;
        } else if offset > 0 && offset < col {
            columns[0] += 1;
        }
    }
    (columns, selected)
}

fn target(mut node: LinkedNode<'_>) -> Option<LinkedNode<'_>> {
    if node.kind().is_trivia()
        || matches!(node.kind(), K::Dollar | K::MathAlignPoint | K::Linebreak)
    {
        return None;
    }
    // Structural tokens select their enclosing expression, not a sibling.
    while let Some(parent) = node.parent() {
        if !matches!(
            (parent.kind(), node.kind()),
            (
                K::MathFieldAccess | K::FieldAccess | K::MathCall | K::FuncCall | K::Parenthesized,
                _
            ) | (
                K::MathArgs | K::Args,
                K::LeftParen | K::RightParen | K::Comma | K::Semicolon
            ) | (K::MathFrac, K::Slash)
                | (K::MathAttach, K::Hat | K::Underscore)
                | (K::MathRoot, K::Root)
                | (K::Math, K::LeftParen | K::RightParen)
        ) {
            break;
        }
        node = parent.clone();
    }
    Some(node)
}

fn collect(node: &SyntaxNode, spans: &mut HashSet<Span>) {
    if !node.span().is_detached() {
        spans.insert(node.span());
    }
    for child in node.children() {
        collect(child, spans);
    }
}

fn tint(paint: &mut Paint, color: &Color) {
    if let Paint::Solid(original) = paint
        && original.alpha() != Some(0.)
    {
        *original = color.clone().with_alpha(original.alpha().unwrap_or(1.));
    }
}

// Copy only changed paths through the frame. Restrict shapes to stroked
// lines (fraction bars, radicals, etc.), never background fills or images.
fn recolor(frame: &Frame, color: &Color, spans: &HashSet<Span>) -> Option<Frame> {
    let items = frame.items().as_slice();
    let mut result = None;
    let mut next = 0;
    for (i, (pos, item)) in items.iter().enumerate() {
        let changed = match item {
            FrameItem::Group(group) => {
                let Some(child) = recolor(&group.frame, color, spans) else {
                    continue;
                };
                let mut group = group.clone();
                group.frame = child;
                FrameItem::Group(group)
            }
            FrameItem::Shape(original, span)
                if spans.contains(span) && matches!(original.geometry, Geometry::Line(_)) =>
            {
                let mut shape = original.clone();
                if let Some(stroke) = &mut shape.stroke {
                    tint(&mut stroke.paint, color);
                }
                if shape == *original {
                    continue;
                }
                FrameItem::Shape(shape, *span)
            }
            FrameItem::Text(text) if text.glyphs.iter().any(|g| spans.contains(&g.span.0)) => {
                let mut colored = text.clone();
                tint(&mut colored.fill, color);
                if let Some(stroke) = &mut colored.stroke {
                    tint(&mut stroke.paint, color);
                }
                if colored.fill == text.fill && colored.stroke == text.stroke {
                    continue;
                }
                FrameItem::Text(colored)
            }
            _ => continue,
        };
        let out = result.get_or_insert_with(|| {
            let mut copy = frame.clone();
            copy.clear();
            copy
        });
        out.push_multiple(items[next..i].iter().cloned());
        next = i + 1;
        let FrameItem::Text(mut text) = changed else {
            out.push(*pos, changed);
            continue;
        };
        if text.glyphs.iter().all(|g| spans.contains(&g.span.0)) {
            out.push(*pos, FrameItem::Text(text));
            continue;
        }
        // Typst can shape several source expressions in one text run.
        let FrameItem::Text(original) = item else {
            unreachable!()
        };
        let mut pos = *pos;
        let glyphs = std::mem::take(&mut text.glyphs);
        for run in glyphs.chunk_by(|a, b| spans.contains(&a.span.0) == spans.contains(&b.span.0)) {
            let mut part = text.clone();
            part.glyphs.extend_from_slice(run);
            if !spans.contains(&run[0].span.0) {
                part.fill = original.fill.clone();
                part.stroke = original.stroke.clone();
            }
            let advance = Point::new(part.width(), -part.height());
            out.push(pos, FrameItem::Text(part));
            pos += advance;
        }
    }
    let mut result = result?;
    result.push_multiple(items[next..].iter().cloned());
    Some(result)
}
