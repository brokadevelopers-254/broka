import { existsSync } from 'node:fs'
import { join } from 'node:path'

import { describe, expect, it } from 'vitest'

import { CATEGORIES } from './categories'
import { categoryArtPath, categoryHeroPath } from './category-art'

describe('store category artwork', () => {
  it('uses the same exact subcategory art as the Flutter store shelf', () => {
    const laptops = categoryArtPath('Electronics', 'Laptops & Computers')
    const networking = categoryArtPath('Electronics', 'Networking')

    expect(laptops).toBe('/store-assets/category-art/electronics/laptops-tablets.webp')
    expect(networking).toBe('/store-assets/category-art/electronics/networking.webp')
    expect(existsSync(join(process.cwd(), 'public', laptops!.slice(1)))).toBe(true)
    expect(existsSync(join(process.cwd(), 'public', networking!.slice(1)))).toBe(true)
  })

  it('falls back to the parent art for unfiled or newly added subcategories', () => {
    expect(categoryArtPath('Fashion', 'A new category')).toBe('/store-assets/category-art/fashion.webp')
    expect(categoryArtPath('Other')).toBe('/store-assets/category-art/services.webp')
    expect(categoryArtPath(null)).toBeNull()
  })
})

describe('category-specific storefront hero artwork', () => {
  it('provides a generated hero banner file for every BROKA top-level category', () => {
    for (const cat of CATEGORIES) {
      const hero = categoryHeroPath(cat.name)
      expect(hero).toMatch(/^\/store-assets\/category-heroes\/.+\.webp$/)
      expect(existsSync(join(process.cwd(), 'public', hero.slice(1))), cat.name).toBe(true)
    }
  })

  it('aliases legacy Vehicles to Automobiles and falls back to other.webp when unknown', () => {
    expect(categoryHeroPath('Vehicles')).toBe('/store-assets/category-heroes/automobiles.webp')
    expect(categoryHeroPath('Unknown Category')).toBe('/store-assets/category-heroes/other.webp')
    expect(categoryHeroPath(null)).toBe('/store-assets/category-heroes/other.webp')
  })
})
