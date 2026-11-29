//
//  MainController+Layout.swift
//  FlowDown
//
//  Created by 秋星桥 on 1/20/25.
//

import UIKit

extension MainController {
    private func createVisibleShadow() {
        contentShadowView.layer.shadowColor = UIColor.black.cgColor
        contentShadowView.layer.shadowOffset = .zero
        contentShadowView.layer.shadowRadius = 8
        #if targetEnvironment(macCatalyst)
            if #available(macOS 26, macCatalyst 26, *) {
                contentShadowView.layer.shadowColor = UIColor.black.cgColor
                contentShadowView.layer.shadowOpacity = 0.05
                contentShadowView.layer.shadowRadius = 8
                contentShadowView.layer.shadowOffset = .zero
            }
        #else
            contentShadowView.layer.shadowOpacity = 0.1
        #endif
    }

    private func removeShadow() {
        contentShadowView.layer.shadowColor = UIColor.clear.cgColor
        contentShadowView.layer.shadowOffset = .zero
        contentShadowView.layer.shadowRadius = 0
        contentShadowView.layer.shadowOpacity = 0
    }

    func setupLayoutAsCatalyst() {
        let sidebarWidth = resolvedSidebarWidth

        sidebarDragger.isHidden = false
        if isSidebarCollapsed {
            sidebar.alpha = 0
            chatView.title.icon.alpha = 0
            sidebarLayoutView.snp.remakeConstraints { make in
                make.left.bottom.top.equalTo(view.safeAreaLayoutGuide).inset(16)
                make.width.equalTo(sidebarWidth)
            }
            // The content covers the whole window now, so the dragger parks at
            // the leading edge instead. Without it there would be nothing left
            // to grab and the sidebar could only come back from the menu.
            // It starts below the title bar to stay clear of the window buttons.
            sidebarDragger.snp.remakeConstraints { make in
                make.left.equalTo(view.safeAreaLayoutGuide)
                make.top.equalToSuperview().offset(Self.catalystTitleBarHeight)
                make.bottom.equalToSuperview()
                make.width.equalTo(SidebarDraggerView.interactiveWidth)
            }
            contentView.layer.cornerRadius = 0
            contentView.layer.cornerCurve = .continuous
            contentView.snp.remakeConstraints { make in
                make.edges.equalToSuperview()
            }
            chatView.setupTitleLayout(64)
            createVisibleShadow()
        } else {
            sidebarDragger.snp.remakeConstraints { make in
                make.right.equalTo(contentView.snp.left)
                make.top.bottom.equalToSuperview()
                make.width.equalTo(SidebarDraggerView.interactiveWidth)
            }
            sidebar.alpha = 1
            chatView.title.icon.alpha = 1
            sidebarLayoutView.snp.remakeConstraints { make in
                make.left.bottom.top.equalTo(view.safeAreaLayoutGuide).inset(16)
                make.width.equalTo(sidebarWidth)
            }
            contentView.layer.cornerRadius = 10
            contentView.layer.cornerCurve = .continuous
            contentView.snp.remakeConstraints { make in
                make.left.equalTo(sidebarLayoutView.snp.right).offset(16)
                make.top.bottom.right.equalToSuperview().inset(10)
            }
            chatView.setupTitleLayout(64)
            createVisibleShadow()
        }
    }

    func setupLayoutAsCompactStyle() {
        appliedSidebarFoldSplit = nil
        sidebarDragger.isHidden = true
        switch isSidebarCollapsed {
        case true:
            sidebarLayoutView.snp.remakeConstraints { make in
                make.left.equalToSuperview().inset(-50)
                make.top.equalTo(view.safeAreaLayoutGuide).inset(20)
                make.bottom.equalTo(view.safeAreaLayoutGuide).inset(sidebarBottomInset)
                make.width.equalTo(view.snp.width).offset(-40)
            }
            gestureLayoutGuide.snp.remakeConstraints { make in
                make.left.equalToSuperview()
                make.top.bottom.equalToSuperview()
                make.width.equalTo(0)
            }
            contentView.layer.cornerRadius = 0
            contentView.snp.remakeConstraints { make in
                make.top.bottom.equalToSuperview()
                make.width.equalToSuperview()
                make.left.equalTo(gestureLayoutGuide.snp.right)
            }
            removeShadow()
        case false:
            sidebarLayoutView.snp.remakeConstraints { make in
                make.top.equalTo(view.safeAreaLayoutGuide).inset(20)
                make.bottom.equalTo(view.safeAreaLayoutGuide).inset(sidebarBottomInset)
                make.left.equalTo(view.safeAreaLayoutGuide).inset(20)
                make.right.equalTo(view.safeAreaLayoutGuide).inset(60)
            }
            gestureLayoutGuide.snp.remakeConstraints { make in
                make.left.equalTo(sidebarLayoutView.snp.right)
                make.top.bottom.equalToSuperview()
                make.width.equalTo(0)
            }
            contentView.layer.cornerRadius = 28
            contentView.snp.remakeConstraints { make in
                make.width.equalToSuperview()
                make.top.bottom.equalTo(sidebarLayoutView)
                make.left.equalTo(gestureLayoutGuide.snp.right).offset(20)
            }
            createVisibleShadow()
        }
    }

    /// How far the sidebar column ends above the bottom of the safe area,
    /// so its settings row stands `FloatingChrome.bottomRowInset` above the
    /// bottom edge, with the column's 20 pt side margin where the bottom
    /// safe area is empty or goes unused. Below zero it reaches into it.
    var sidebarBottomInset: CGFloat {
        let safeBottom = view.safeAreaInsets.bottom
        return FloatingChrome.bottomRowInset(
            safeAreaBottom: safeBottom,
            unused: FloatingChrome.unusedBottomSafeArea(of: view),
            margin: Self.relaxedLayoutSpacing,
        ) - safeBottom
    }

    func setupLayoutAsRelaxedStyle() {
        // A partly folded iPhone Duo puts the sidebar before the fold and the
        // chat after it. Without a fold the user's width applies.
        let foldSplit = allowSidebarPersistence ? sidebarSplitAtFold() : nil
        appliedSidebarFoldSplit = foldSplit
        let sidebarWidth = foldSplit?.sidebarWidth ?? resolvedSidebarWidth
        // The fold sets the width then, so a drag would change nothing on
        // screen. Collapsed, the dragger is still the handle that reopens it.
        sidebarDragger.isHidden = foldSplit != nil && !isSidebarCollapsed
        switch isSidebarCollapsed {
        case true:
            sidebarLayoutView.snp.remakeConstraints { make in
                make.left.equalToSuperview().offset(-50)
                make.top.equalTo(view.safeAreaLayoutGuide).inset(20)
                make.bottom.equalTo(view.safeAreaLayoutGuide).inset(sidebarBottomInset)
                make.width.equalTo(sidebarWidth)
            }
            gestureLayoutGuide.snp.remakeConstraints { make in
                make.left.equalToSuperview()
                make.top.bottom.equalToSuperview()
                make.width.equalTo(0)
            }
            contentView.layer.cornerRadius = 8
            contentView.snp.remakeConstraints { make in
                make.top.bottom.equalToSuperview()
                make.width.equalToSuperview()
                make.left.equalTo(gestureLayoutGuide.snp.right)
            }
            removeShadow()
        case false:
            sidebarLayoutView.snp.remakeConstraints { make in
                make.top.equalTo(view.safeAreaLayoutGuide).inset(20)
                make.bottom.equalTo(view.safeAreaLayoutGuide).inset(sidebarBottomInset)
                make.left.equalTo(view.safeAreaLayoutGuide).inset(Self.relaxedLayoutSpacing)
                make.width.equalTo(sidebarWidth)
            }
            gestureLayoutGuide.snp.remakeConstraints { make in
                make.left.equalTo(sidebarLayoutView.snp.right)
                make.top.bottom.equalToSuperview()
                make.width.equalTo(0)
            }
            if allowSidebarPersistence {
                contentView.layer.cornerRadius = 0
                contentView.snp.remakeConstraints { make in
                    make.left.equalTo(gestureLayoutGuide.snp.right)
                        .offset(foldSplit?.chatSpacing ?? Self.relaxedLayoutSpacing)
                    make.right.equalToSuperview()
                    make.top.bottom.equalToSuperview()
                }
                removeShadow()
            } else {
                contentView.layer.cornerRadius = 28
                contentView.snp.remakeConstraints { make in
                    make.left.equalTo(gestureLayoutGuide.snp.right).offset(20)
                    make.width.equalToSuperview()
                    make.top.bottom.equalTo(sidebarLayoutView)
                }
                createVisibleShadow()
            }
        }
    }
}
